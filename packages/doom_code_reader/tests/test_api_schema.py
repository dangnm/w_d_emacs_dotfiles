"""The answer checker of the API backend (engine/api/schema.py), which replaces the jsonschema package."""

from __future__ import annotations

import unittest
from typing import Any

from engine.api.loop import first_error
from engine.api.schema import Validator
from engine.api.types import ApiError


def _problems(schema: dict[str, Any], value: Any) -> list[tuple[tuple[Any, ...], str]]:
    return [(tuple(p.absolute_path), p.message) for p in Validator(schema).iter_errors(value)]


class ValidatorTests(unittest.TestCase):
    def test_a_matching_answer_has_no_problems(self) -> None:
        schema = {"type": "object", "properties": {"answer": {"type": "string"}}, "required": ["answer"]}

        self.assertEqual(_problems(schema, {"answer": "it returns 1"}), [])

    def test_a_missing_required_property_is_named(self) -> None:
        schema = {"type": "object", "properties": {"answer": {"type": "string"}}, "required": ["answer"]}

        self.assertEqual(_problems(schema, {}), [((), "'answer' is a required property")])

    def test_a_wrong_type_is_reported_at_its_path(self) -> None:
        schema = {"type": "object", "properties": {"answer": {"type": "string"}}}

        self.assertEqual(_problems(schema, {"answer": 5}), [(("answer",), "5 is not of type 'string'")])

    def test_items_are_checked_with_their_index_in_the_path(self) -> None:
        schema = {"type": "object", "properties": {"refs": {"type": "array", "items": {"type": "string"}}}}

        self.assertEqual(_problems(schema, {"refs": ["a", 2]}), [(("refs", 1), "2 is not of type 'string'")])

    def test_integers_and_numbers_are_told_apart_and_booleans_are_not_numbers(self) -> None:
        self.assertEqual(_problems({"type": "integer"}, 3), [])
        self.assertEqual(_problems({"type": "integer"}, 3.0), [])
        self.assertEqual(len(_problems({"type": "integer"}, 3.5)), 1)
        self.assertEqual(_problems({"type": "number"}, 3.5), [])
        self.assertEqual(len(_problems({"type": "number"}, True)), 1)
        self.assertEqual(len(_problems({"type": "integer"}, True)), 1)

    def test_a_list_of_types_accepts_any_of_them(self) -> None:
        schema = {"type": ["string", "null"]}

        self.assertEqual(_problems(schema, None), [])
        self.assertEqual(_problems(schema, "x"), [])
        self.assertEqual(len(_problems(schema, 1)), 1)

    def test_pattern_is_a_search_like_jsonschema(self) -> None:
        schema = {"type": "object", "properties": {"path": {"type": "string", "pattern": r"\.py$"}}}

        self.assertEqual(_problems(schema, {"path": "a/b.py"}), [])
        self.assertEqual(len(_problems(schema, {"path": "a/b.txt"})), 1)

    def test_enum_const_and_lengths(self) -> None:
        self.assertEqual(_problems({"enum": ["low", "high"]}, "low"), [])
        self.assertEqual(len(_problems({"enum": ["low", "high"]}, "max")), 1)
        self.assertEqual(_problems({"const": 1}, 1), [])
        self.assertEqual(len(_problems({"const": 1}, 2)), 1)
        self.assertEqual(len(_problems({"type": "string", "minLength": 2}, "a")), 1)
        self.assertEqual(len(_problems({"type": "string", "maxLength": 2}, "abc")), 1)
        self.assertEqual(len(_problems({"type": "array", "minItems": 2}, [1])), 1)
        self.assertEqual(len(_problems({"type": "array", "maxItems": 1}, [1, 2])), 1)

    def test_additional_properties_false_refuses_unknown_names(self) -> None:
        schema = {"type": "object", "properties": {"answer": {"type": "string"}}, "additionalProperties": False}

        self.assertEqual(len(_problems(schema, {"answer": "x", "extra": 1})), 1)
        self.assertEqual(_problems(schema, {"answer": "x"}), [])

    def test_additional_properties_schema_checks_the_unknown_values(self) -> None:
        schema = {"type": "object", "additionalProperties": {"type": "integer"}}

        self.assertEqual(_problems(schema, {"a": 1}), [])
        self.assertEqual(_problems(schema, {"a": "x"}), [(("a",), "'x' is not of type 'integer'")])

    def test_annotations_are_allowed_and_other_keywords_are_refused(self) -> None:
        self.assertEqual(_problems({"$schema": "x", "title": "t", "description": "d", "type": "string"}, "a"), [])
        with self.assertRaises(ApiError) as caught:
            Validator({"type": "object", "oneOf": [{"type": "string"}]})
        self.assertEqual(caught.exception.code, "bad_schema")
        self.assertIn("oneOf", caught.exception.message)

    def test_a_refused_keyword_inside_a_property_is_also_refused(self) -> None:
        with self.assertRaises(ApiError):
            Validator({"type": "object", "properties": {"a": {"type": "string", "format": "email"}}})

    def test_every_answer_schema_of_the_engine_can_be_checked(self) -> None:
        from engine.models import schema as models

        names = [name for name in vars(models) if name.endswith("_SCHEMA")]
        self.assertTrue(names)
        for name in names:
            with self.subTest(name=name):
                Validator(getattr(models, name))

    def test_first_error_gives_the_path_and_the_message(self) -> None:
        schema = {"type": "object", "properties": {"refs": {"type": "array", "items": {"type": "string"}}}}

        self.assertEqual(first_error(Validator(schema), {"refs": ["a", 2]}), "refs/1: 2 is not of type 'string'")
        self.assertIsNone(first_error(Validator(schema), {"refs": ["a"]}))


if __name__ == "__main__":
    unittest.main()
