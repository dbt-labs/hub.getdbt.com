#!/usr/bin/env python3
"""Check that the built API matches its OpenAPI definition.

Run after `bundle exec middleman build`. Every JSON file under build/api/v1
must either match a path in the spec and validate against that path's 200
response schema, or be listed in UNDOCUMENTED. Every path in the spec must
match at least one built file.

Validation is strict: a field the spec doesn't describe fails, because the
API serves package records as-is and a new field in them is otherwise
silent drift. The strictness lives here rather than in the published spec,
so clients are not told the Hub will never add fields.

    python3 scripts/validate_api_spec.py --spec source/api/v1/openapi.yaml --build build
"""

import argparse
import copy
import json
import os
import re
import sys
from pathlib import Path

import yaml
from jsonschema import Draft202012Validator

API_ROOT = "api/v1"

# in GitHub Actions, warnings are printed as annotations on the pull request
GITHUB_ACTIONS = os.environ.get("GITHUB_ACTIONS") == "true"

# keywords whose values are subschemas, and those whose values are lists or
# maps of subschemas
SUBSCHEMA = {"items", "additionalProperties", "not"}
SUBSCHEMA_LIST = {"allOf", "anyOf", "oneOf"}
SUBSCHEMA_MAP = {"properties"}

# files under build/api/v1 that are not API responses
NOT_ENDPOINTS = {"/index.html", "/openapi.json", "/openapi.yaml"}

# endpoints that aren't maintained and have no matching OpenAPI spec
UNDOCUMENTED = [
    "/packages.json",
    "/versions.json",
    "/{namespace}/{package}/{version}.json",
]

MAX_ERRORS_PER_FILE = 5


def path_pattern(template):
    parts = re.split(r"(\{[^}]+\})", template)
    return re.compile("^" + "".join("[^/]+" if p.startswith("{") else re.escape(p) for p in parts) + "$")


def inline(node, spec):
    """Replace every local $ref with a copy of its target, keeping sibling keywords"""
    if isinstance(node, list):
        return [inline(item, spec) for item in node]
    if not isinstance(node, dict):
        return node
    node = {key: inline(value, spec) for key, value in node.items()}
    if "$ref" in node:
        target = spec
        for key in node.pop("$ref").lstrip("#/").split("/"):
            target = target[key]
        node = {**inline(copy.deepcopy(target), spec), **node}
    return node


def strict(schema, allof_branch=False):
    """Forbid properties a schema doesn't describe

    An allOf branch is left open, since its siblings describe the rest of the
    object; the schema holding the allOf is closed instead, and
    unevaluatedProperties sees properties from every branch.
    """
    schema = dict(schema)
    for key in SUBSCHEMA & schema.keys():
        if isinstance(schema[key], dict):
            schema[key] = strict(schema[key])
    for key in SUBSCHEMA_LIST & schema.keys():
        schema[key] = [strict(s, allof_branch=key == "allOf") for s in schema[key]]
    for key in SUBSCHEMA_MAP & schema.keys():
        schema[key] = {name: strict(s) for name, s in schema[key].items()}
    describes_object = "properties" in schema or "allOf" in schema
    open_map = "additionalProperties" in schema or "unevaluatedProperties" in schema
    if describes_object and not open_map and not allof_branch:
        schema["unevaluatedProperties"] = False
    return schema


def field_label(parent, name):
    return f"{parent}.{name}" if parent else name


def documented_fields(schema, label="", out=None):
    """Every field the schema describes, as a dotted path"""
    out = set() if out is None else out
    for name, sub in schema.get("properties", {}).items():
        out.add(field_label(label, name))
        documented_fields(sub, field_label(label, name), out)
    if isinstance(schema.get("additionalProperties"), dict):
        documented_fields(schema["additionalProperties"], field_label(label, "*"), out)
    if isinstance(schema.get("items"), dict):
        documented_fields(schema["items"], label + "[]", out)
    for key in SUBSCHEMA_LIST & schema.keys():
        for sub in schema[key]:
            documented_fields(sub, label, out)
    return out


def served_fields(schema, instance, label="", out=None):
    """The documented fields that appear in a response, as dotted paths"""
    out = set() if out is None else out
    if isinstance(instance, dict):
        for name, sub in schema.get("properties", {}).items():
            if name in instance:
                out.add(field_label(label, name))
                served_fields(sub, instance[name], field_label(label, name), out)
        if isinstance(schema.get("additionalProperties"), dict):
            for value in instance.values():
                served_fields(schema["additionalProperties"], value, field_label(label, "*"), out)
    if isinstance(instance, list) and isinstance(schema.get("items"), dict):
        for item in instance:
            served_fields(schema["items"], item, label + "[]", out)
    for key in SUBSCHEMA_LIST & schema.keys():
        for sub in schema[key]:
            served_fields(sub, instance, label, out)
    return out


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--spec", required=True, type=Path)
    parser.add_argument("--build", required=True, type=Path)
    args = parser.parse_args()

    spec = yaml.safe_load(args.spec.read_text())

    # one validator per documented path, with $refs inlined so each schema
    # can be closed where it is used
    endpoints = []
    for template, ops in spec["paths"].items():
        content = ops.get("get", {}).get("responses", {}).get("200", {}).get("content", {})
        if "application/json" not in content:
            continue
        schema = inline(content["application/json"]["schema"], spec)
        endpoints.append({
            "template": template,
            "pattern": path_pattern(template),
            "schema": schema,
            "validator": Draft202012Validator(strict(schema)),
            "matched": 0,
            "served": set(),
        })

    api_dir = args.build / API_ROOT
    if not api_dir.is_dir():
        sys.exit(f"{api_dir} not found; run `bundle exec middleman build` first")

    undocumented = [path_pattern(template) for template in UNDOCUMENTED]
    problems = []
    checked = 0
    for file in sorted(api_dir.rglob("*")):
        if not file.is_file():
            continue
        route = "/" + file.relative_to(api_dir).as_posix()
        if route in NOT_ENDPOINTS:
            continue
        endpoint = next((e for e in endpoints if e["pattern"].match(route)), None)
        if endpoint is None:
            if not any(p.match(route) for p in undocumented):
                problems.append(f"{route}: built but not in the spec (add it to openapi.yaml or UNDOCUMENTED)")
            continue

        endpoint["matched"] += 1
        checked += 1
        try:
            body = json.loads(file.read_text())
        except json.JSONDecodeError as e:
            problems.append(f"{route}: not valid JSON ({e})")
            continue
        served_fields(endpoint["schema"], body, out=endpoint["served"])
        errors = sorted(endpoint["validator"].iter_errors(body), key=lambda e: list(e.absolute_path))
        for error in errors[:MAX_ERRORS_PER_FILE]:
            location = "/".join(str(p) for p in error.absolute_path) or "(root)"
            problems.append(f"{route}: {location}: {error.message}")
        if len(errors) > MAX_ERRORS_PER_FILE:
            problems.append(f"{route}: ...and {len(errors) - MAX_ERRORS_PER_FILE} more")

    for endpoint in endpoints:
        if endpoint["matched"] == 0:
            problems.append(f"{endpoint['template']}: in the spec but no built file matches it")

    # a documented field no response has is not an error: it may be
    # documented ahead of the records that will carry it, or it may have
    # been dropped from them
    warnings = [
        f"{endpoint['template']}: {field}: documented but no response has it"
        for endpoint in endpoints if endpoint["matched"]
        for field in sorted(documented_fields(endpoint["schema"]) - endpoint["served"])
    ]

    print(f"Validated {checked} responses against {len(endpoints)} documented paths:")
    for endpoint in endpoints:
        print(f"  {endpoint['template']} ({endpoint['matched']})")
    if warnings:
        print(f"\n{len(warnings)} warning(s):")
        for warning in warnings:
            print(f"::warning::{warning}" if GITHUB_ACTIONS else f"  {warning}")
    if problems:
        print(f"\n{len(problems)} problem(s):", file=sys.stderr)
        for problem in problems:
            print(f"  {problem}", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
