"""Read PyTorch .pt files as numpy memory maps, without importing torch.

A .pt file written by torch.save is a zip archive: data.pkl describes the object
and each tensor's bytes sit in data/<key>, stored uncompressed. We unpickle only
the handful of classes a dict of tensors needs (anything else is refused, so a
.pt file cannot run code here) and map each tensor's bytes straight from disk.
"""
from __future__ import annotations

import collections
import pickle
import struct
import zipfile
from pathlib import Path

import numpy as np

DTYPES = {
    "FloatStorage": np.float32, "DoubleStorage": np.float64, "HalfStorage": np.float16,
    "LongStorage": np.int64, "IntStorage": np.int32, "ShortStorage": np.int16,
    "CharStorage": np.int8, "ByteStorage": np.uint8, "BoolStorage": np.bool_,
}


def _data_offset(path: Path, info: zipfile.ZipInfo) -> int:
    with open(path, "rb") as f:
        f.seek(info.header_offset)
        header = f.read(30)
    if header[:4] != b"PK\x03\x04":
        raise ValueError(f"{path}: bad zip local header for {info.filename}")
    name_len, extra_len = struct.unpack("<HH", header[26:30])
    return info.header_offset + 30 + name_len + extra_len


def load(path: str | Path) -> object:
    path = Path(path)
    zf = zipfile.ZipFile(path)
    pkl_name = next(n for n in zf.namelist() if n.endswith("/data.pkl") or n == "data.pkl")
    prefix = pkl_name[: -len("data.pkl")]

    def storage_array(stype: str, key: str, numel: int) -> np.ndarray:
        info = zf.getinfo(f"{prefix}data/{key}")
        if info.compress_type != zipfile.ZIP_STORED:
            raise ValueError(f"{path}: tensor data is compressed, cannot map it")
        dtype = np.dtype(DTYPES[stype])
        return np.memmap(path, dtype=dtype, mode="r", offset=_data_offset(path, info), shape=(numel,))

    def rebuild_tensor(storage, offset, size, stride, *_):
        stype, key, numel = storage
        base = storage_array(stype, key, numel)
        item = base.dtype.itemsize
        reach = offset + sum((n - 1) * st for n, st in zip(size, stride) if n > 0)
        if offset < 0 or any(st < 0 for st in stride) or (0 not in size and reach >= numel):
            raise ValueError(f"{path}: tensor layout reaches past its storage")
        return np.lib.stride_tricks.as_strided(base[offset:], shape=tuple(size),
                                               strides=tuple(s * item for s in stride), writeable=False)

    class Unpickler(pickle.Unpickler):
        def find_class(self, module, name):
            if module == "torch._utils" and name == "_rebuild_tensor_v2":
                return rebuild_tensor
            if module == "torch" and name in DTYPES:
                return name
            if module == "collections" and name == "OrderedDict":
                return collections.OrderedDict
            raise pickle.UnpicklingError(f"refusing to load {module}.{name}")

        def persistent_load(self, pid):
            # ('storage', storage_type, key, location, numel)
            _, stype, key, _, numel = pid
            if not isinstance(stype, str):
                stype = getattr(stype, "__name__", str(stype))
            return (stype, key, numel)

    return Unpickler(zf.open(pkl_name)).load()
