def parse_version(text: str) -> tuple[int, int, int]:
    major, minor, patch = (int(part) for part in text.split("."))
    return major, minor, patch


def is_newer(current: str, candidate: str) -> bool:
    return parse_version(candidate) > parse_version(current)


def bump_minor(version: str) -> str:
    major, minor, _ = parse_version(version)
    return f"{major}.{minor + 1}.0"


def is_stable(version: str) -> bool:
    return not version.startswith("0.")


def main() -> None:
    print(is_newer("1.4.2", "1.10.0"), bump_minor("1.4.2"), is_stable("0.9.1"))


if __name__ == "__main__":
    main()
