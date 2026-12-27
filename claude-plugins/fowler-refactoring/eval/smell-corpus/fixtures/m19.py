class Ledger:
    def __init__(self) -> None:
        self.balance = 0.0

    def apply(self, delta: float) -> float:
        self.balance += delta
        return self.balance


class Journal:
    def __init__(self) -> None:
        self.entries: list[tuple[float, str]] = []

    def note(self, stamp: float, text: str) -> None:
        self.entries.append((stamp, text))


def deposit(ledger: Ledger, journal: Journal, stamp: float, amount: float) -> None:
    ledger.apply(amount)
    journal.note(stamp, f"in {amount:.2f}")


def withdraw(ledger: Ledger, journal: Journal, stamp: float, amount: float) -> None:
    ledger.apply(-amount)
    journal.note(stamp, f"out {amount:.2f}")


def close_out(ledger: Ledger, journal: Journal, stamp: float) -> float:
    journal.note(stamp, "closed")
    return ledger.balance


def main() -> None:
    ledger, journal = Ledger(), Journal()
    deposit(ledger, journal, 0.0, 50.0)
    withdraw(ledger, journal, 1.0, 20.0)
    print(close_out(ledger, journal, 2.0), len(journal.entries))


if __name__ == "__main__":
    main()
