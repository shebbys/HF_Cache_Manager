import fcntl
import hashlib
import json
import os
import re
import sys
import tarfile
from pathlib import Path
from urllib.error import HTTPError, URLError
from urllib.parse import quote, urlencode, urljoin, urlsplit
from urllib.request import Request, urlopen

lock_path, action, *args = sys.argv[1:]
if lock_path:
    lock = open(lock_path, "a")
    fcntl.flock(lock, fcntl.LOCK_EX)

def checksum(path, algorithm, prefix=b""):
    digest = hashlib.new(algorithm)
    digest.update(prefix)
    with path.open("rb") as stream:
        while chunk := stream.read(1024 * 1024):
            digest.update(chunk)
    return digest.hexdigest()


def hub_token():
    token = os.getenv("HF_TOKEN") or os.getenv("HUGGING_FACE_HUB_TOKEN")
    if token:
        return token.strip()
    if os.getenv("HF_HUB_DISABLE_IMPLICIT_TOKEN", "").upper() in {"1", "ON", "YES", "TRUE"}:
        return None
    home = Path(os.getenv("HF_HOME", Path.home() / ".cache" / "huggingface"))
    try:
        return Path(os.getenv("HF_TOKEN_PATH", home / "token")).read_text().strip()
    except FileNotFoundError:
        return None
    except OSError:
        raise SystemExit("Could not read the Hugging Face token for this cache.") from None


def hub_files(repo, revision, filename=None):
    endpoint = os.getenv("HF_ENDPOINT", "https://huggingface.co").rstrip("/")
    repo_path = quote(repo, safe="/")
    revision_path = quote(revision, safe="")
    origin = urlsplit(endpoint)
    if not origin.hostname or origin.username or origin.scheme not in {"https", "http"}:
        raise SystemExit("The configured Hugging Face endpoint is invalid.")
    token = hub_token()
    base = f"{endpoint}/api/models/{repo_path}"
    if filename is None:
        url = f"{base}/tree/{revision_path}?recursive=true"
        data = None
    else:
        url = f"{base}/paths-info/{revision_path}"
        data = urlencode({"paths": filename, "expand": "false"}).encode("ascii")

    seen = set()
    while url is not None:
        if url in seen:
            raise SystemExit("The Hugging Face file list repeated a page.")
        seen.add(url)
        request = Request(url, data=data, headers={"Accept": "application/json"})
        if token:
            request.add_unredirected_header("Authorization", "Bearer " + token)
        try:
            with urlopen(request, timeout=30) as response:
                files = json.load(response)
                links = response.headers.get("Link", "")
        except HTTPError as error:
            if error.code in {401, 403}:
                raise SystemExit("Hugging Face denied access. Check the token for this cache.") from None
            if error.code == 404:
                raise SystemExit(f"Hugging Face could not find {repo} at revision {revision}.") from None
            raise SystemExit(f"Hugging Face returned HTTP {error.code} while fetching checksums.") from None
        except (URLError, TimeoutError):
            raise SystemExit("Could not reach Hugging Face to fetch the published checksums.") from None
        except ValueError:
            raise SystemExit("Hugging Face returned an invalid checksum list.") from None

        if not isinstance(files, list) or any(not isinstance(item, dict) for item in files):
            raise SystemExit("Hugging Face returned an invalid checksum list.")
        yield from (item for item in files if item.get("type") == "file")
        match = re.search(r'<([^>]+)>\s*;\s*rel="next"', links) if data is None else None
        url = urljoin(url, match[1]) if match else None
        if url:
            parsed = urlsplit(url)
            if (parsed.scheme, parsed.netloc) != (origin.scheme, origin.netloc):
                raise SystemExit("The Hugging Face file list changed to a different host.")


def model_file_group(name):
    path = Path(name)
    shard = re.fullmatch(r"(.+)-([0-9]+)-of-([0-9]+)(\.[^.]+)", path.name)
    if shard:
        return ("shards", path.parent, shard[1], int(shard[3]), shard[4])
    external_data = re.fullmatch(r"(.+\.onnx)(?:[_.]data)?", path.name, flags=re.IGNORECASE)
    if external_data:
        return ("onnx", path.parent, external_data[1])
    return None


def stage_model_file(stage, name, path):
    relative = Path(name)
    if relative.is_absolute() or ".." in relative.parts:
        raise SystemExit(f"Unsafe snapshot path: {name}")
    if not path.is_file():
        raise SystemExit(f"Missing file: {name}")
    target = stage / relative
    target.parent.mkdir(parents=True, exist_ok=True)
    target.symlink_to(path.resolve())


if action == "stage-snapshot":
    repo, revision, root, manifest, stage = args
    stage = Path(stage)
    root = Path(root)
    cache_entry = root.parent.parent.resolve()
    shared_blobs = (cache_entry.parent / "blobs").resolve()
    cached_models = json.loads(Path(manifest).read_text())
    if not cached_models:
        raise SystemExit("No cached model weights were found in this revision.")
    published = {metadata["path"]: metadata for metadata in hub_files(repo, revision)}
    unknown = cached_models.keys() - published.keys()
    if unknown:
        raise SystemExit(f"No published checksum for {min(unknown)}.")

    # A partially downloaded format must have all shards that belong to it.
    groups = {group for name in cached_models if (group := model_file_group(name)) is not None}
    required = cached_models.keys() | {name for name in published if model_file_group(name) in groups}
    for name in sorted(required):
        relative = Path(name)
        path = Path(cached_models[name]) if name in cached_models else root / relative
        if relative.is_absolute() or ".." in relative.parts:
            raise SystemExit(f"Unsafe snapshot path: {name}")
        resolved = path.resolve()
        if not (resolved.is_relative_to(cache_entry) or resolved.is_relative_to(shared_blobs)):
            raise SystemExit(f"Snapshot file points outside the cache: {name}")
        stage_model_file(stage, name, path)
elif action == "stage-hub-file":
    filename, path, stage = args
    stage_model_file(Path(stage), filename, Path(path))
elif action == "verify-file":
    path, expected = args
    if not re.fullmatch(r"[a-f0-9]{64}", expected) or checksum(Path(path), "sha256") != expected:
        raise SystemExit(f"SHA-256 mismatch: {Path(path).name}")
elif action == "pack":
    root, archive = map(Path, args)
    with tarfile.open(archive, "w") as tar:
        tar.add(root, arcname="entry")
elif action == "unpack":
    archive, stage = map(Path, args)
    with tarfile.open(archive, "r:") as tar:
        for member in tar:
            parts = Path(member.name).parts
            if not parts or parts[0] != "entry" or ".." in parts:
                raise ValueError("Unexpected archive path")
            if member.issym():
                target = (stage / member.name).parent / member.linkname
                if not target.resolve().is_relative_to((stage / "entry").resolve()):
                    raise ValueError("Symbolic link escapes the cache entry")
            if not (member.isfile() or member.isdir() or member.issym()):
                raise ValueError("Unsupported archive member")
            tar.extract(member, stage, filter="data")
elif action == "hf":
    if lock_path:
        os.set_inheritable(lock.fileno(), True)
    try:
        os.execvp(args[0], args)
    except FileNotFoundError as error:
        raise SystemExit(
            f"Could not launch the Hugging Face CLI ({args[0]}): {error.strerror}. "
            "Install or repair `hf` on the Mac hosting this cache. If it is in a "
            "virtual environment, set the app's Python executable to that environment's python."
        ) from None
    except OSError as error:
        raise SystemExit(f"Could not launch the Hugging Face CLI ({args[0]}): {error.strerror}.") from None
elif action == "direct":
    import urllib.request
    source, partial, final, validator = args
    partial, final, validator = map(Path, (partial, final, validator))
    if final.is_file():
        sys.exit(0)
    etag = validator.read_text() if validator.is_file() else ""
    offset = partial.stat().st_size if etag and partial.is_file() else 0
    headers = {"Range": f"bytes={offset}-", "If-Range": etag} if offset else {}
    request = urllib.request.Request(source, headers=headers)
    try:
        response = urllib.request.urlopen(request, timeout=60)
    except urllib.error.HTTPError as error:
        if error.code != 416 or not offset:
            raise
        response = urllib.request.urlopen(source, timeout=60)
    with response:
        if response.status == 206:
            match = re.fullmatch(r"bytes (\d+)-(\d+)/(\d+)", response.headers.get("Content-Range", ""))
            if not match or int(match[1]) != offset or int(match[2]) + 1 != int(match[3]):
                raise ValueError("Unexpected download range")
            expected = int(match[3])
        else:
            offset = 0
            length = response.headers.get("Content-Length")
            expected = int(length) if length is not None else None
            validator.unlink(missing_ok=True)
        received = offset
        last_percent = -1
        with partial.open("ab" if offset else "wb") as output:
            tag = response.headers.get("ETag", "")
            if tag.startswith('"') and tag.endswith('"'):
                validator.write_text(tag)
            while chunk := response.read(1024 * 1024):
                output.write(chunk)
                received += len(chunk)
                if expected:
                    percent = min(100, received * 100 // expected)
                    if percent != last_percent:
                        print(f"HF_CACHE_PROGRESS: {percent}%", flush=True)
                        last_percent = percent
        if expected is not None and partial.stat().st_size != expected:
            raise IOError("Download ended before the expected size")
    os.replace(partial, final)
    validator.unlink(missing_ok=True)
