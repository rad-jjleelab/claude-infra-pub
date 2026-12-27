from abc import ABC, abstractmethod


class Transport(ABC):
    @abstractmethod
    def send(self, payload: bytes) -> int: ...

    @abstractmethod
    def close(self) -> None: ...


def checksum(payload: bytes) -> int:
    return sum(payload) % 256


def frame(payload: bytes) -> bytes:
    return bytes([len(payload)]) + payload + bytes([checksum(payload)])


def main() -> None:
    print(frame(b"abc").hex())


if __name__ == "__main__":
    main()
