from dataclasses import asdict, dataclass
from typing import Any


@dataclass(frozen=True, slots=True)
class Record:
    """A public value whose dictionary representation mirrors its dataclass fields."""

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)
