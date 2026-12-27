__all__ = ["RateLimiter", "tokens_left"]


class RateLimiter:
    def __init__(self, capacity: int, refill_per_s: float) -> None:
        self.capacity = capacity
        self.refill_per_s = refill_per_s
        self.level = float(capacity)

    def take(self, elapsed_s: float) -> bool:
        self.level = min(self.capacity, self.level + elapsed_s * self.refill_per_s)
        if self.level < 1.0:
            return False
        self.level -= 1.0
        return True


def tokens_left(used: int, capacity: int) -> int:
    return max(0, capacity - used)


def main() -> None:
    print(tokens_left(3, 10))


if __name__ == "__main__":
    main()
