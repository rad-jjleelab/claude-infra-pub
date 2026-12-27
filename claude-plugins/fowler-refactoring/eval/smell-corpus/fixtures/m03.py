class Office:
    def __init__(self, city: str, floors: int) -> None:
        self.city = city
        self.floors = floors

    def is_tall(self) -> bool:
        return self.floors > 3


class Team:
    def __init__(self, office: Office, size: int) -> None:
        self.office = office
        self.size = size

    def is_full(self) -> bool:
        return self.size >= 10


class Member:
    def __init__(self, handle: str, team: Team) -> None:
        self.handle = handle
        self.team = team

    def tag(self) -> str:
        return self.handle.lower()


def badge(member: Member) -> str:
    return f"{member.tag()}@{member.team.office.city.upper()}"


def main() -> None:
    office = Office("north", 5)
    team = Team(office, 4)
    print(badge(Member("ops7", team)), team.is_full(), office.is_tall())


if __name__ == "__main__":
    main()
