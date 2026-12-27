class Planner:
    def __init__(self, capacity: int) -> None:
        self.capacity = capacity
        self.pending: list[int] | None = None

    def plan(self, jobs: list[int]) -> list[list[int]]:
        self.pending = sorted((j for j in jobs if j <= self.capacity), reverse=True)
        planned = []
        while self.pending:
            planned.append(self._fill())
        self.pending = None
        return planned

    def _fill(self) -> list[int]:
        batch: list[int] = []
        room = self.capacity
        for job in list(self.pending):
            if job <= room:
                batch.append(job)
                room -= job
                self.pending.remove(job)
        return batch


def main() -> None:
    print(Planner(10).plan([7, 5, 4, 3, 2, 12]))


if __name__ == "__main__":
    main()
