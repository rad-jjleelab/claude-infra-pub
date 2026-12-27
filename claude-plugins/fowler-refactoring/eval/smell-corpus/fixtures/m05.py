import random


def retry_delay(attempt: int, seed: int | None = None) -> float:
    rng = random.Random(seed)
    # Capped at 30 s: a longer cap was measured to fail every retry.
    base = min(30.0, 0.5 * 2**attempt)
    return base * rng.uniform(0.8, 1.0)


def schedule(attempts: int) -> list[float]:
    return [retry_delay(n, seed=n) for n in range(attempts)]


def main() -> None:
    print([round(d, 2) for d in schedule(4)])


if __name__ == "__main__":
    main()
