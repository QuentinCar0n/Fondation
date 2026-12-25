public enum ModuleID: String, Codable, CaseIterable, Sendable {
    case cpu, gpu, ram, network, disk, battery, sensors
}

public enum MetricKey: String, Codable, Sendable {
    case cpuTotal, cpuUser, cpuSystem, cpuCores
    case gpuUtil, gpuMemory
    case ramUsed, ramPressure
    case netIn, netOut
    case diskUsed, diskRead, diskWrite
    case batteryPercent
    case tempHottest, tempCPU, tempGPU
    case fanRPM
}

public enum RateUnit: String, Codable, Sendable { case bytes, bits }
public enum TempUnit: String, Codable, Sendable { case celsius, fahrenheit }
