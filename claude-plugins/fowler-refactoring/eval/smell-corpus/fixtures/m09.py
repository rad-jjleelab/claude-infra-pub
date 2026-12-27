MAX_BATCH = 64


def batches(items: list[int]) -> list[list[int]]:
    return [items[i:i + MAX_BATCH] for i in range(0, len(items), MAX_BATCH)]


def report(items: list[int]) -> str:
    groups = batches(items)
    return f"{len(groups)} groups, largest {max(map(len, groups), default=0)}"


def main() -> None:
    print(report(list(range(150))))


if __name__ == "__main__":
    main()
