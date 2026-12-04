"""Publish a validated sibling file or directory without a check/rename race."""

from __future__ import annotations

import errno
import os
import sys
from pathlib import Path


def publication_path(path: Path, *, overwrite: bool) -> Path:
    # For exclusive publication the last name itself must be free, even if it
    # currently points to a missing file. Explicit replacement keeps its old target semantics.
    return path.resolve() if overwrite else path.parent.resolve() / path.name


def publish_staged(staged: Path, destination: Path, *, overwrite: bool = False) -> None:
    """Atomically publish to the destination. The caller cleans up its staging area."""
    if overwrite:
        os.replace(staged, destination)
        return
    if os.name == "nt":
        # Windows rename is exclusive, including when the destination is an empty directory.
        os.rename(staged, destination)
        return

    # POSIX rename can silently replace even an existing empty directory. Both native
    # exclusive-rename variants work for entire directories as well as regular files.
    import ctypes

    libc = ctypes.CDLL(None, use_errno=True)
    src, dst = os.fsencode(staged), os.fsencode(destination)
    result: int | None = None
    if sys.platform == "darwin" and hasattr(libc, "renamex_np"):
        rename = libc.renamex_np
        rename.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
        result = rename(src, dst, 0x4)  # RENAME_EXCL
    elif sys.platform.startswith("linux") and hasattr(libc, "renameat2"):
        rename = libc.renameat2
        rename.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
        at_fdcwd = -100
        result = rename(at_fdcwd, src, at_fdcwd, dst, 1)  # RENAME_NOREPLACE
    if result == 0:
        return
    error = errno.ENOSYS if result is None else ctypes.get_errno()
    if error in (errno.ENOSYS, errno.EINVAL, errno.ENOTSUP, errno.EOPNOTSUPP) and staged.is_file():
        # Older POSIX systems may still provide exclusive creation via a hard link.
        os.link(staged, destination)
        return
    raise OSError(error, os.strerror(error), str(destination))
