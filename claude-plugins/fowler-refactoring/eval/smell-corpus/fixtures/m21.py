class Palette:
    SHADES = ["red", "amber", "green"]

    def __init__(self, level: int) -> None:
        self.level = level

    def shade(self) -> str:
        index = min(self.level, len(Palette.SHADES) - 1)
        return Palette.SHADES[index]

    def is_last(self) -> bool:
        return self.shade() == Palette.SHADES[-1]


def main() -> None:
    print([Palette(n).shade() for n in range(4)], Palette(9).is_last())


if __name__ == "__main__":
    main()
