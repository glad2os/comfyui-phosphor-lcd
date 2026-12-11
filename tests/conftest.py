"""Load the node pack without ComfyUI: a minimal stand-in for comfy_api.latest.

Only the names the pack uses exist here. ComfyUI never imports this folder: it loads the pack's
__init__.py, and .comfyignore keeps tests/ out of the registry archive.
"""

import importlib.util
import sys
import types
from pathlib import Path

import pytest


class _Input:
    def __init__(self, name, **kwargs):
        self.name = name
        self.kwargs = kwargs


class _Output:
    def __init__(self, **kwargs):
        self.kwargs = kwargs


def _io_type(name):
    return type(name, (), {"Input": type(f"{name}Input", (_Input,), {}), "Output": type(f"{name}Output", (_Output,), {})})


class ComfyNode:
    pass


class NodeOutput:
    def __init__(self, *result):
        self.result = result


class Schema:
    def __init__(self, **kwargs):
        self.__dict__.update(kwargs)


class ComfyExtension:
    pass


io = types.SimpleNamespace(
    ComfyNode=ComfyNode, NodeOutput=NodeOutput, Schema=Schema,
    **{t: _io_type(t) for t in ("Image", "Combo", "Float", "Int", "String", "Boolean", "Color")},
)

if "comfy_api.latest" not in sys.modules:
    latest = types.ModuleType("comfy_api.latest")
    latest.io, latest.ComfyExtension = io, ComfyExtension
    sys.modules.setdefault("comfy_api", types.ModuleType("comfy_api")).latest = latest
    sys.modules["comfy_api.latest"] = latest


def _load_pack():
    path = Path(__file__).resolve().parents[1] / "__init__.py"
    spec = importlib.util.spec_from_file_location("phosphor_lcd", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


@pytest.fixture(scope="session")
def pack():
    return _load_pack()
