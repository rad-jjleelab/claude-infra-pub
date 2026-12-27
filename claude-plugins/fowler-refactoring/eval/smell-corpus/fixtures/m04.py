class Entry:
    def __init__(self, key: str, expiry: float) -> None:
        self.key = key
        self.expiry = expiry

    def is_stale(self, now: float) -> bool:
        return self.expiry <= now


def remove_expired(entries: list[Entry], now: float) -> int:
    return sum(1 for entry in entries if entry.is_stale(now))


def status_line(entries: list[Entry], now: float) -> str:
    stale = remove_expired(entries, now)
    return f"{stale} of {len(entries)} stale"


def main() -> None:
    entries = [Entry("a", 5.0), Entry("b", 50.0)]
    print(status_line(entries, 10.0))


if __name__ == "__main__":
    main()
