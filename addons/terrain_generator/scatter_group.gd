@tool
class_name ScatterGroup
extends Resource

@export var name: String = "New Group"
@export var scenes: Array[PackedScene] = []

@export_range(0.0, 10.0, 0.001) var density: float = 0.05
@export var min_height: float = -1000.0
@export var max_height: float = 1000.0
@export_range(0.0, 90.0) var max_slope_degrees: float = 45.0

@export var random_rotation: bool = true
@export_range(0.0, 1.0) var scale_variation: float = 0.2
@export var align_to_normal: bool = false

## Highly recommended for grass / dense props
@export var use_multimesh: bool = false
