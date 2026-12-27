class Desk:
    def __init__(self, lead: str, seats: int) -> None:
        self._lead = lead
        self._seats = seats

    def lead(self) -> str:
        return self._lead

    def is_small(self) -> bool:
        return self._seats < 4


class Lane:
    def __init__(self, desk: Desk) -> None:
        self._desk = desk

    def desk(self) -> Desk:
        return self._desk


class Ticket:
    def __init__(self, lane: Lane, urgent: bool) -> None:
        self._lane = lane
        self.urgent = urgent

    def lane(self) -> Lane:
        return self._lane


def escalation_target(ticket: Ticket) -> str:
    return ticket.lane().desk().lead().upper() if ticket.urgent else "queue"


def main() -> None:
    desk = Desk("kim", 3)
    print(escalation_target(Ticket(Lane(desk), True)), desk.is_small())


if __name__ == "__main__":
    main()
