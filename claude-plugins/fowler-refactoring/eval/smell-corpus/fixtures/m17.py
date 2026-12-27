def drift(left: list[float], right: list[float]) -> float:
    low_l, high_l = min(left), max(left)
    span_l = (high_l - low_l) / (high_l + low_l) if high_l + low_l else 0.0
    low_r, high_r = min(right), max(right)
    span_r = (high_r - low_r) / (high_r + low_r) if high_r + low_r else 0.0
    return round(span_l - span_r, 3)


def main() -> None:
    print(drift([2.0, 4.0, 3.0], [1.0, 1.5]))


if __name__ == "__main__":
    main()
