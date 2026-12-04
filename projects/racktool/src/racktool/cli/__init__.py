"""Command-line entry points for RackTool."""

import json


def print_json(payload: object) -> None:
    """Emit the indented UTF-8 JSON used by CLI result streams."""
    print(json.dumps(payload, ensure_ascii=False, indent=2, sort_keys=True))
