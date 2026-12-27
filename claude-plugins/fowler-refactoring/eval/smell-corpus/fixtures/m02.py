from dataclasses import dataclass


@dataclass(frozen=True)
class ScanResult:
    tokens: tuple[str, ...]
    unknown: int


def scan_words(text: str, known: frozenset[str]) -> ScanResult:
    tokens = tuple(text.split())
    return ScanResult(tokens, sum(1 for t in tokens if t not in known))


def emit(result: ScanResult) -> str:
    return f"{len(result.tokens)} tokens, {result.unknown} unknown"


def main() -> None:
    print(emit(scan_words("alpha beta gamma", frozenset({"alpha", "beta"}))))


if __name__ == "__main__":
    main()
