class Uploader:
    def __init__(self, chunk: int, resumable: bool) -> None:
        self.chunk = chunk
        self.offset: int | None = 0 if resumable else None

    def send(self, size: int) -> int:
        parts = -(-size // self.chunk)
        if self.offset is not None:
            self.offset += parts * self.chunk
        return parts

    def resume_point(self) -> int:
        return self.offset if self.offset is not None else 0


def main() -> None:
    for resumable in (True, False):
        uploader = Uploader(256, resumable)
        print(uploader.send(1000), uploader.resume_point())


if __name__ == "__main__":
    main()
