class Customer:
    def __init__(self, limit: float, payments: list[int], grace_days: int) -> None:
        self.limit = limit
        self.payments = payments
        self.grace_days = grace_days

    def is_new(self) -> bool:
        return not self.payments


class Invoice:
    def __init__(self, amount: float, customer: Customer) -> None:
        self.amount = amount
        self.customer = customer

    def penalty(self) -> float:
        late = [d for d in self.customer.payments if d > self.customer.grace_days]
        share = len(late) / max(1, len(self.customer.payments))
        return round(share * self.customer.limit * 0.01, 2)

    def total(self) -> float:
        return self.amount + self.penalty()


def main() -> None:
    buyer = Customer(500.0, [3, 12, 40, 5], 10)
    print(Invoice(80.0, buyer).total(), buyer.is_new())


if __name__ == "__main__":
    main()
