class Account:
    def __init__(self, principal: float, rate: float, fees: float) -> None:
        self.principal = principal
        self.rate = rate
        self.fees = fees

    def is_overdrawn(self) -> bool:
        return self.principal < 0


class Statement:
    def __init__(self, heading: str) -> None:
        self.heading = heading

    def amount_due(self, account: Account) -> float:
        if account.is_overdrawn():
            return account.fees
        interest = account.principal * account.rate
        return account.principal + interest + account.fees

    def render(self, account: Account) -> str:
        return f"{self.heading}: {self.amount_due(account):.2f}"


def main() -> None:
    print(Statement("due").render(Account(100.0, 0.05, 2.0)))


if __name__ == "__main__":
    main()
