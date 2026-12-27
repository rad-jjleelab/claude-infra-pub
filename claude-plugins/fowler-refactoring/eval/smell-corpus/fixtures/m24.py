def clamp_ratio(part: float, whole: float) -> float:
    """Return part / whole limited to the range 0 to 1, or 0 when whole is 0."""
    if whole == 0:
        return 0.0
    return max(0.0, min(1.0, part / whole))


def fill_bar(part: float, whole: float, width: int = 10) -> str:
    filled = round(clamp_ratio(part, whole) * width)
    return "#" * filled + "." * (width - filled)


def main() -> None:
    print(fill_bar(3.0, 4.0), fill_bar(5.0, 0.0))


if __name__ == "__main__":
    main()
