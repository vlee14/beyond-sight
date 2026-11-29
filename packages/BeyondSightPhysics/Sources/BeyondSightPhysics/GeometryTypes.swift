import Foundation

/// 2D point in meters on the floor plane (X = right, Y = forward/depth on top-down map).
public struct Point2D: Codable, Hashable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    public static let zero = Point2D(x: 0, y: 0)

    public func distance(to other: Point2D) -> Double {
        let dx = x - other.x
        let dy = y - other.y
        return (dx * dx + dy * dy).squareRoot()
    }

    public func squaredDistance(to other: Point2D) -> Double {
        let dx = x - other.x
        let dy = y - other.y
        return dx * dx + dy * dy
    }

    public static func + (lhs: Point2D, rhs: Point2D) -> Point2D {
        Point2D(x: lhs.x + rhs.x, y: lhs.y + rhs.y)
    }

    public static func - (lhs: Point2D, rhs: Point2D) -> Point2D {
        Point2D(x: lhs.x - rhs.x, y: lhs.y - rhs.y)
    }

    public static func * (lhs: Point2D, rhs: Double) -> Point2D {
        Point2D(x: lhs.x * rhs, y: lhs.y * rhs)
    }
}

/// 3D point in meters in ARKit world coordinates (X = right, Y = up, Z = backward).
public struct Point3D: Codable, Hashable, Sendable {
    public var x: Double
    public var y: Double
    public var z: Double

    public init(x: Double, y: Double, z: Double) {
        self.x = x
        self.y = y
        self.z = z
    }

    public static let zero = Point3D(x: 0, y: 0, z: 0)

    /// Projects ARKit 3D world space (X, Y-up, Z) onto the 2D floorplan plane (X, Z).
    public var floorPoint: Point2D {
        Point2D(x: x, y: z)
    }

    public func distance(to other: Point3D) -> Double {
        let dx = x - other.x
        let dy = y - other.y
        let dz = z - other.z
        return (dx * dx + dy * dy + dz * dz).squareRoot()
    }
}

public enum WallMaterial: String, Codable, Hashable, Sendable, CaseIterable {
    case drywall
    case wood
    case glass
    case brick
    case concrete

    /// Typical 2.4 GHz single-pass attenuation in dB.
    public var typicalAttenuationDB: Double {
        switch self {
        case .drywall: return 3.0
        case .wood: return 3.5
        case .glass: return 2.0
        case .brick: return 6.5
        case .concrete: return 11.0
        }
    }
}

/// A straight wall segment in 2D floorplan coordinates.
public struct WallSegment: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var start: Point2D
    public var end: Point2D
    public var height: Double
    public var material: WallMaterial

    public init(
        id: UUID = UUID(),
        start: Point2D,
        end: Point2D,
        height: Double = 2.6,
        material: WallMaterial = .drywall
    ) {
        self.id = id
        self.start = start
        self.end = end
        self.height = height
        self.material = material
    }

    public var length: Double {
        start.distance(to: end)
    }
}

/// Door or open passage along a wall.
public struct DoorOpening: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var start: Point2D
    public var end: Point2D

    public init(id: UUID = UUID(), start: Point2D, end: Point2D) {
        self.id = id
        self.start = start
        self.end = end
    }
}

/// Simplified furniture / landmark box exported from RoomPlan.
public struct RoomObject: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var category: String
    public var center: Point2D
    public var width: Double
    public var depth: Double
    public var yawRadians: Double

    public init(
        id: UUID = UUID(),
        category: String,
        center: Point2D,
        width: Double,
        depth: Double,
        yawRadians: Double = 0
    ) {
        self.id = id
        self.category = category
        self.center = center
        self.width = width
        self.depth = depth
        self.yawRadians = yawRadians
    }
}

public struct FloorBounds: Codable, Hashable, Sendable {
    public var minX: Double
    public var maxX: Double
    public var minY: Double
    public var maxY: Double

    public init(minX: Double, maxX: Double, minY: Double, maxY: Double) {
        self.minX = minX
        self.maxX = maxX
        self.minY = minY
        self.maxY = maxY
    }

    public var width: Double { max(0.5, maxX - minX) }
    public var height: Double { max(0.5, maxY - minY) }
    public var center: Point2D { Point2D(x: (minX + maxX) * 0.5, y: (minY + maxY) * 0.5) }
}

/// Complete parametric floorplan (from RoomPlan LiDAR, ARKit fallback, or Sandbox simulator).
public struct FloorPlan: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var walls: [WallSegment]
    public var doors: [DoorOpening]
    public var objects: [RoomObject]
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        name: String = "Scanned Space",
        walls: [WallSegment] = [],
        doors: [DoorOpening] = [],
        objects: [RoomObject] = [],
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.walls = walls
        self.doors = doors
        self.objects = objects
        self.createdAt = createdAt
    }

    public func bounds(padding: Double = 0.6) -> FloorBounds {
        var xs: [Double] = []
        var ys: [Double] = []
        for wall in walls {
            xs.append(wall.start.x)
            xs.append(wall.end.x)
            ys.append(wall.start.y)
            ys.append(wall.end.y)
        }
        for obj in objects {
            xs.append(obj.center.x)
            ys.append(obj.center.y)
        }
        guard let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max() else {
            return FloorBounds(minX: -4, maxX: 4, minY: -3, maxY: 3)
        }
        return FloorBounds(
            minX: minX - padding,
            maxX: maxX + padding,
            minY: minY - padding,
            maxY: maxY + padding
        )
    }

    /// Counts how many walls are crossed by the line segment from `a` to `b`, excluding open doorways.
    public func wallCrossings(from a: Point2D, to b: Point2D) -> [WallSegment] {
        walls.filter { wall in
            guard let intersection = GeometryMath.segmentIntersection(a, b, wall.start, wall.end) else {
                return false
            }
            // If intersection falls inside a door opening, don't count it as a solid wall crossing.
            for door in doors {
                if GeometryMath.pointToSegmentDistance(intersection, door.start, door.end) < 0.15 {
                    return false
                }
            }
            return true
        }
    }

    /// Estimates cumulative 2.4 GHz wall attenuation along a straight-line path.
    public func estimatedWallAttenuationDB(from a: Point2D, to b: Point2D) -> Double {
        wallCrossings(from: a, to: b).reduce(0.0) { $0 + $1.material.typicalAttenuationDB }
    }

    /// Default 8m x 5m two-room apartment with a central drywall partition and doorway.
    public static func demoTwoRoomApartment() -> FloorPlan {
        let walls: [WallSegment] = [
            // Outer perimeter: X in [0, 8], Y in [0, 5]
            WallSegment(start: Point2D(x: 0, y: 0), end: Point2D(x: 8, y: 0), material: .drywall),
            WallSegment(start: Point2D(x: 8, y: 0), end: Point2D(x: 8, y: 5), material: .drywall),
            WallSegment(start: Point2D(x: 8, y: 5), end: Point2D(x: 0, y: 5), material: .drywall),
            WallSegment(start: Point2D(x: 0, y: 5), end: Point2D(x: 0, y: 0), material: .drywall),
            // Interior drywall partition separating Room A (x < 4) and Room B (x > 4)
            WallSegment(start: Point2D(x: 4, y: 0), end: Point2D(x: 4, y: 5), material: .drywall)
        ]
        let doors: [DoorOpening] = [
            DoorOpening(start: Point2D(x: 4, y: 3.7), end: Point2D(x: 4, y: 4.55))
        ]
        let objects: [RoomObject] = [
            RoomObject(category: "Sofa", center: Point2D(x: 1.8, y: 1.1), width: 2.1, depth: 0.85),
            RoomObject(category: "Desk", center: Point2D(x: 6.4, y: 1.0), width: 1.5, depth: 0.75),
            RoomObject(category: "Table", center: Point2D(x: 1.8, y: 3.1), width: 1.1, depth: 0.65)
        ]
        return FloorPlan(
            name: "Demo Two-Room Lab (Drywall Partition)",
            walls: walls,
            doors: doors,
            objects: objects
        )
    }
}

/// Uniform 2D voxel grid covering a floorplan for Radio Tomographic Imaging.
public struct VoxelGrid: Codable, Hashable, Sendable {
    public let columns: Int
    public let rows: Int
    public let cellSize: Double
    public let origin: Point2D

    public init(bounds: FloorBounds, cellSize: Double = 0.35, maxVoxels: Int = 520) {
        var resolvedCell = max(0.15, cellSize)
        var cols = max(4, Int(ceil(bounds.width / resolvedCell)))
        var rws = max(4, Int(ceil(bounds.height / resolvedCell)))
        while cols * rws > maxVoxels {
            resolvedCell *= 1.12
            cols = max(4, Int(ceil(bounds.width / resolvedCell)))
            rws = max(4, Int(ceil(bounds.height / resolvedCell)))
        }
        self.columns = cols
        self.rows = rws
        self.cellSize = resolvedCell
        self.origin = Point2D(x: bounds.minX, y: bounds.minY)
    }

    public var count: Int { columns * rows }

    public func center(column: Int, row: Int) -> Point2D {
        Point2D(
            x: origin.x + (Double(column) + 0.5) * cellSize,
            y: origin.y + (Double(row) + 0.5) * cellSize
        )
    }

    public func center(at index: Int) -> Point2D {
        let row = index / columns
        let col = index % columns
        return center(column: col, row: row)
    }

    public var allCenters: [Point2D] {
        var result: [Point2D] = []
        result.reserveCapacity(count)
        for r in 0..<rows {
            for c in 0..<columns {
                result.append(center(column: c, row: r))
            }
        }
        return result
    }
}

public enum GeometryMath {
    /// Returns the intersection point of segments AB and CD, if they intersect strictly/inclusively.
    public static func segmentIntersection(
        _ a: Point2D,
        _ b: Point2D,
        _ c: Point2D,
        _ d: Point2D
    ) -> Point2D? {
        let r = b - a
        let s = d - c
        let denom = r.x * s.y - r.y * s.x
        if abs(denom) < 1e-9 { return nil }
        let qp = c - a
        let t = (qp.x * s.y - qp.y * s.x) / denom
        let u = (qp.x * r.y - qp.y * r.x) / denom
        if t >= 0.0 && t <= 1.0 && u >= 0.0 && u <= 1.0 {
            return Point2D(x: a.x + t * r.x, y: a.y + t * r.y)
        }
        return nil
    }

    public static func pointToSegmentDistance(_ p: Point2D, _ a: Point2D, _ b: Point2D) -> Double {
        let ab = b - a
        let lenSq = ab.x * ab.x + ab.y * ab.y
        if lenSq < 1e-12 { return p.distance(to: a) }
        let t = max(0.0, min(1.0, ((p.x - a.x) * ab.x + (p.y - a.y) * ab.y) / lenSq))
        let proj = Point2D(x: a.x + t * ab.x, y: a.y + t * ab.y)
        return p.distance(to: proj)
    }
}
