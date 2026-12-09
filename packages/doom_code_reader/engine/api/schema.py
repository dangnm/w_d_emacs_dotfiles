"""Checks an answer against its JSON Schema, on the Python standard library only.

It implements the keywords the Code Reader answer schemas use: type, properties, required, items, pattern,
enum, const, additionalProperties, minItems, maxItems, minLength and maxLength. A schema with any other
keyword is refused when the validator is made, so the reader never accepts an answer it cannot check.
Errors are reported in the order the schema lists them, one problem per call to :func:`first_error`.
"""

from __future__ import annotations

import re
from collections.abc import Iterator
from typing import Any

from engine.api.types import ApiError

_ANNOTATIONS = frozenset({"$schema", "$id", "title", "description", "$comment", "default", "examples"})
_CHECKED = frozenset({
    "type", "properties", "required", "items", "pattern", "enum", "const", "additionalProperties",
    "minItems", "maxItems", "minLength", "maxLength",
})
_TYPE_NAMES = frozenset({"object", "array", "string", "boolean", "null", "integer", "number"})


class SchemaProblem:
    """One way in which a value does not match. ``absolute_path`` locates it in the value."""

    def __init__(self, path: tuple[str | int, ...], message: str) -> None:
        self.absolute_path = path
        self.message = message


class Validator:
    """Checks values against SCHEMA. Raise ApiError when the schema uses a keyword this module does not check."""

    def __init__(self, schema: dict[str, Any]) -> None:
        _refuse_unknown_keywords(schema)
        self._schema = schema

    def iter_errors(self, value: Any) -> Iterator[SchemaProblem]:
        yield from _problems(self._schema, value, ())


def _refuse_unknown_keywords(schema: Any) -> None:
    if not isinstance(schema, dict):
        raise ApiError("bad_schema", "the answer schema must be a JSON object")
    unknown = sorted(set(schema) - _CHECKED - _ANNOTATIONS)
    if unknown:
        raise ApiError("bad_schema", f"the answer schema uses '{unknown[0]}', which the API backend cannot check")
    properties = schema.get("properties", {})
    if not isinstance(properties, dict):
        raise ApiError("bad_schema", "'properties' in the answer schema must be an object")
    for sub in properties.values():
        _refuse_unknown_keywords(sub)
    if isinstance(schema.get("items"), dict):
        _refuse_unknown_keywords(schema["items"])
    if isinstance(schema.get("additionalProperties"), dict):
        _refuse_unknown_keywords(schema["additionalProperties"])


def _problems(schema: dict[str, Any], value: Any, path: tuple[str | int, ...]) -> Iterator[SchemaProblem]:
    if "type" in schema and not _is_of_type(value, schema["type"]):
        wanted = schema["type"] if isinstance(schema["type"], list) else [schema["type"]]
        yield SchemaProblem(path, f"{_show(value)} is not of type {', '.join(repr(t) for t in wanted)}")
        return
    if "const" in schema and value != schema["const"]:
        yield SchemaProblem(path, f"{_show(value)} was expected to be {_show(schema['const'])}")
    if "enum" in schema and value not in schema["enum"]:
        yield SchemaProblem(path, f"{_show(value)} is not one of {_show(schema['enum'])}")
    if isinstance(value, str):
        if "minLength" in schema and len(value) < schema["minLength"]:
            yield SchemaProblem(path, f"{_show(value)} is too short")
        if "maxLength" in schema and len(value) > schema["maxLength"]:
            yield SchemaProblem(path, f"{_show(value)} is too long")
        if "pattern" in schema and not re.search(schema["pattern"], value):
            yield SchemaProblem(path, f"{_show(value)} does not match {schema['pattern']!r}")
    if isinstance(value, list):
        if "minItems" in schema and len(value) < schema["minItems"]:
            yield SchemaProblem(path, f"{_show(value)} is too short")
        if "maxItems" in schema and len(value) > schema["maxItems"]:
            yield SchemaProblem(path, f"{_show(value)} is too long")
        if isinstance(schema.get("items"), dict):
            for index, item in enumerate(value):
                yield from _problems(schema["items"], item, path + (index,))
    if isinstance(value, dict):
        properties = schema.get("properties", {})
        for name in schema.get("required", []):
            if name not in value:
                yield SchemaProblem(path, f"{name!r} is a required property")
        for name, sub in properties.items():
            if name in value:
                yield from _problems(sub, value[name], path + (name,))
        extra = [name for name in value if name not in properties]
        additional = schema.get("additionalProperties")
        if additional is False:
            for name in extra:
                yield SchemaProblem(path, f"Additional properties are not allowed ({name!r} was unexpected)")
        elif isinstance(additional, dict):
            for name in extra:
                yield from _problems(additional, value[name], path + (name,))


def _is_of_type(value: Any, wanted: Any) -> bool:
    names = wanted if isinstance(wanted, list) else [wanted]
    return any(_matches(value, name) for name in names if name in _TYPE_NAMES)


def _matches(value: Any, name: str) -> bool:
    if name == "object":
        return isinstance(value, dict)
    if name == "array":
        return isinstance(value, list)
    if name == "string":
        return isinstance(value, str)
    if name == "boolean":
        return isinstance(value, bool)
    if name == "null":
        return value is None
    if name == "integer":
        return (isinstance(value, int) and not isinstance(value, bool)) or (
            isinstance(value, float) and value.is_integer())
    if name == "number":
        return isinstance(value, (int, float)) and not isinstance(value, bool)
    return False


def _show(value: Any) -> str:
    # The wording follows the jsonschema package's messages, which show a value with repr().
    text = repr(value)
    return text if len(text) <= 80 else text[:77] + "..."
