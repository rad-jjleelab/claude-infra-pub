MAX_ITEMS = 0.75


def needs_resize(used: int, slots: int) -> bool:
    return used / slots > MAX_ITEMS


def resized(slots: int) -> int:
    return slots * 2


def main() -> None:
    slots = 8
    for used in (3, 7):
        print(used, needs_resize(used, slots) and resized(slots))


if __name__ == "__main__":
    main()
