def inbound_charge(weights: list[float], rate: float) -> float:
    fees = [w * rate + (4.0 if w > 20.0 else 0.0) for w in weights]
    return round(sum(fees), 2)


def outbound_charge(weights: list[float], rate: float) -> float:
    fees = [w * rate + (4.0 if w > 20.0 else 0.0) for w in weights]
    return round(sum(fees) * 1.1, 2)


def main() -> None:
    weights = [3.0, 25.0, 12.5]
    print(inbound_charge(weights, 1.5), outbound_charge(weights, 1.5))


if __name__ == "__main__":
    main()
