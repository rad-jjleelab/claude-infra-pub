import math


class Shape:
    def __init__(self, kind: str, size: float) -> None:
        self.kind = kind
        self.size = size

    def area(self) -> float:
        if self.kind == "circle":
            return math.pi * self.size**2
        return self.size**2


class Renderer:
    def __init__(self, scale: float) -> None:
        self.scale = scale

    def area(self, shape: Shape) -> float:
        if shape.kind == "circle":
            return math.pi * (shape.size * self.scale) ** 2
        return (shape.size * self.scale) ** 2

    def label(self, shape: Shape) -> str:
        if shape.kind == "circle":
            return f"round {self.area(shape):.1f}"
        return f"boxy {self.area(shape):.1f}"


def main() -> None:
    renderer = Renderer(2.0)
    for shape in (Shape("circle", 1.0), Shape("square", 3.0)):
        print(shape.area(), renderer.label(shape))


if __name__ == "__main__":
    main()
