def meanOf(values: list[float]) -> float:
    if not values:
        raise ValueError("empty")
    return sum(values) / len(values)


def spread(values: list[float]) -> float:
    centre = meanOf(values)
    return max(abs(v - centre) for v in values)


def main() -> None:
    print(meanOf([1.0, 2.0, 4.0]), spread([1.0, 2.0, 4.0]))


if __name__ == "__main__":
    main()
