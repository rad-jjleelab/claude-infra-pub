from collections.abc import Iterator
from dataclasses import dataclass


@dataclass(frozen=True, slots=True)
class Reading:
    channel: str
    value: float
    flagged: bool = False


def parse_lines(lines: list[str]) -> Iterator[Reading]:
    for line in lines:
        channel, raw = line.split("=")
        value = float(raw)
        yield Reading(channel.strip(), value, value < 0)


def per_channel(readings: Iterator[Reading]) -> dict[str, float]:
    sums: dict[str, float] = {}
    for item in readings:
        if not item.flagged:
            sums[item.channel] = sums.get(item.channel, 0.0) + item.value
    return sums


def main() -> None:
    print(per_channel(parse_lines(["a=1.5", "b=-2", "a=0.5"])))


if __name__ == "__main__":
    main()
