class Formatter:
    def __init__(self, width: int, options: dict[str, str] | None = None) -> None:
        self.width = width
        self.options = options or {}

    def fit(self, text: str) -> str:
        return text[:self.width].ljust(self.width)


def table(rows: list[str]) -> str:
    fmt = Formatter(12)
    return "\n".join(fmt.fit(row) for row in rows)


def main() -> None:
    print(table(["alpha", "a much longer cell"]))


if __name__ == "__main__":
    main()
