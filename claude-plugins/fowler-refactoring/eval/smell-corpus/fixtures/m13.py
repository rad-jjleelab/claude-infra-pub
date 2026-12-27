class PriceBook:
    def __init__(self) -> None:
        self._prices: dict[str, float] = {}

    def put(self, code: str, price: float) -> None:
        self._prices[code] = price

    def get(self, code: str) -> float:
        return self._prices[code]

    def drop(self, code: str) -> None:
        del self._prices[code]

    def size(self) -> int:
        return len(self._prices)


class Storefront:
    def __init__(self, book: PriceBook) -> None:
        self._book = book

    def put(self, code: str, price: float) -> None:
        self._book.put(code, price)

    def get(self, code: str) -> float:
        return self._book.get(code)

    def drop(self, code: str) -> None:
        self._book.drop(code)

    def size(self) -> int:
        return self._book.size()


def main() -> None:
    shop = Storefront(PriceBook())
    shop.put("k1", 2.5)
    shop.put("k2", 4.0)
    shop.drop("k1")
    print(shop.get("k2"), shop.size())


if __name__ == "__main__":
    main()
