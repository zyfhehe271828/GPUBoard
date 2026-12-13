import XCTest
@testable import GPUBoard

final class DashboardTests: XCTestCase {
    #if DEBUG
    @MainActor
    func testInitialAddressIsValidatedAndUsedOnlyOnFirstLaunch() throws {
        let suite = "GPUBoardTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let invalid = DashboardStore(defaults: defaults, initialAddress: "http://example.org")
        XCTAssertTrue(invalid.address.isEmpty)
        let first = DashboardStore(defaults: defaults, initialAddress: "100.68.10.20")
        XCTAssertEqual(first.address, "http://100.68.10.20:8765")
        let relaunched = DashboardStore(defaults: defaults, initialAddress: nil)
        XCTAssertEqual(relaunched.address, first.address)
        try relaunched.saveAddress("100.68.10.23")
        let updated = DashboardStore(defaults: defaults, initialAddress: "100.68.10.20")
        XCTAssertEqual(updated.address, "http://100.68.10.23:8765")
    }
    #endif

    func testNormalizesTailscaleAddresses() throws {
        XCTAssertEqual(try DashboardEndpoint.statusURL(for: " 100.68.10.20 ").absoluteString,
                       "http://100.68.10.20:8765/api/status")
        XCTAssertEqual(try DashboardEndpoint.statusURL(for: "http://mac.example.ts.net:8765/").absoluteString,
                       "http://mac.example.ts.net:8765/api/status")
        XCTAssertEqual(try DashboardEndpoint.statusURL(for: "https://monitor.example.net/api/status").absoluteString,
                       "https://monitor.example.net/api/status")
    }

    func testRejectsInvalidAddressesAndPublicHTTP() {
        for address in ["", "ftp://localhost", "http://0.0.0.0:8765", "http://example.net",
                        "http://100.128.0.1", "http://user:pass@100.68.10.20:8765",
                        "http://100.68.10.20:8765/?query=1", "http://127.0.0.1:65536"] {
            XCTAssertThrowsError(try DashboardEndpoint.statusURL(for: address), address)
        }
    }

    func testDecodesReadOnlyOverviewAndFiltersJobs() throws {
        let snapshot = try XCTUnwrap(decode(connected: true, age: 1).liveSnapshot)
        XCTAssertEqual(snapshot.hostname, "gpu-server")
        let gpu = try XCTUnwrap(snapshot.gpus.first)
        XCTAssertEqual(gpu.util, 43.5)
        XCTAssertNil(gpu.temp)
        XCTAssertEqual(gpu.processes.filter(\.isCompute).map(\.user), ["trainer", "other"])
        XCTAssertEqual(gpu.processes.filter { !$0.isCompute }.map(\.user), ["gdm"])
        XCTAssertEqual(snapshot.jobs.map(\.scene), ["Truck"])
        XCTAssertEqual(snapshot.jobs.first?.totalSteps, 60_000)
    }

    func testTaskOwnershipComesFromCollector() throws {
        let data = """
        {"sample_time":1,"gpus":[],"jobs":[
          {"method":"Demo","scene":"Visible","owner":"lab","status":"running","stage":"train"},
          {"method":"Demo","scene":"Hidden","owner":"other","status":"running","stage":"train"}]}
        """
        let decoder = JSONDecoder()
        XCTAssertTrue(try decoder.decode(DashboardSnapshot.self, from: Data(data.utf8)).jobs.isEmpty)
        let named = data.replacingOccurrences(of: "\"gpus\"", with: "\"detail_user\":\"lab\",\"gpus\"")
        let snapshot = try decoder.decode(DashboardSnapshot.self, from: Data(named.utf8))
        XCTAssertEqual(snapshot.jobs.map(\.scene), ["Visible"])
    }

    func testHidesDetailsWhenSSHIsOfflineOrSnapshotIsStale() throws {
        XCTAssertNil(try decode(connected: false, age: 1).liveSnapshot)
        XCTAssertNil(try decode(connected: true, age: 31).liveSnapshot)
        XCTAssertNil(try decode(connected: true, age: nil).liveSnapshot)
    }

    private func trainingJob(_ counters: String) throws -> TrainingJob {
        let json = """
        {"owner":"trainer","status":"running","method":"Demo","scene":"Trial","stage":"train",\(counters)}
        """
        return try JSONDecoder().decode(TrainingJob.self, from: Data(json.utf8))
    }

    func testEpochProgressAndMultipleCards() throws {
        let job = try trainingJob(#""unit":"epoch","step":3,"total_steps":12,"gpu_indices":[3,1]"#)
        XCTAssertEqual(job.unitLabel, "轮")
        XCTAssertEqual(job.firstGPU, 1)
        XCTAssertEqual(job.gpuText, "1、3")
        XCTAssertEqual(job.current, 3)
        XCTAssertEqual(job.goal, 12)
        XCTAssertEqual(job.fraction, 0.25)
    }

    func testResumingKeepsTaskIdentityAndUsesOverallSteps() throws {
        let older = try trainingJob(#""task_id":"run-a","pid":30,"iteration":500,"iterations":500,"step":500,"total_steps":2000"#)
        let job = try trainingJob(#""task_id":"run-a","pid":41,"iteration":250,"iterations":1500,"step":750,"total_steps":2000,"stages":[{"name":"render","status":"planned"}]"#)
        XCTAssertEqual(older.id, job.id)
        XCTAssertEqual(job.current, 750)
        XCTAssertEqual(job.goal, 2000)
        XCTAssertEqual(job.unitLabel, "步")
        XCTAssertEqual(job.fraction, 0.375)
        XCTAssertEqual(job.stages?.first?.displayName, "渲染")
        let other = try trainingJob(#""task_id":"run-b","pid":42"#)
        XCTAssertNotEqual(job.id, other.id)
    }

    func testIncompleteOrInvalidCountersDoNotImplyCompletion() throws {
        let currentOnly = try trainingJob(#""unit":"epoch","step":7,"percent":100"#)
        let totalOnly = try trainingJob(#""total_steps":500,"iteration":9,"iterations":10"#)
        XCTAssertNil(currentOnly.goal)
        XCTAssertNil(currentOnly.fraction)
        XCTAssertNil(totalOnly.current)
        XCTAssertNil(totalOnly.fraction)
        XCTAssertNil(try trainingJob(#""step":12,"total_steps":10"#).fraction)
        XCTAssertNil(try trainingJob(#""step":0,"total_steps":0"#).fraction)
        XCTAssertEqual(try trainingJob(#""step":0,"total_steps":100"#).fraction, 0)
    }

    func testOverallProgressRequiresComparableCompleteCounters() throws {
        let legacy = try trainingJob(#""iteration":50,"iterations":100"#)
        let current = try trainingJob(#""unit":"iteration","step":50,"total_steps":300"#)
        let epoch = try trainingJob(#""unit":"epoch","step":3,"total_steps":10"#)
        let unknown = try trainingJob(#""step":40"#)
        XCTAssertEqual(legacy.fraction, 0.5)
        XCTAssertEqual(TrainingJob.overallFraction([legacy, current]), 0.25)
        XCTAssertNil(TrainingJob.overallFraction([legacy, epoch]))
        XCTAssertNil(TrainingJob.overallFraction([legacy, unknown]))
        XCTAssertNil(TrainingJob.overallFraction([]))
    }

    func testOnlyContinuousZeroOnTheSameGPUExceedsThreeMinutes() {
        var monitor = GPUIdleMonitor()
        for second in stride(from: 0, through: 180, by: 5) {
            monitor.update(hostname: "A", time: Double(second), readings: [
                .init(index: 0, uuid: "a", utilization: 0),
                .init(index: 1, uuid: "b", utilization: second == 100 ? 0.1 : 0),
                .init(index: 2, uuid: "c", utilization: second == 40 ? nil : 0),
                .init(index: 3, uuid: "d", utilization: 0)
            ])
            XCTAssertTrue(monitor.idleIndices.isEmpty)
        }
        XCTAssertFalse(monitor.update(hostname: "A", time: 180, readings: []))
        monitor.update(hostname: "A", time: 185, readings: [
            .init(index: 3, uuid: "d", utilization: 0),
            .init(index: 2, uuid: "c", utilization: 0),
            .init(index: 1, uuid: "b", utilization: 0),
            .init(index: 0, uuid: "a", utilization: 0)
        ])
        XCTAssertEqual(monitor.idleIndices, [0, 3])
        XCTAssertEqual(monitor.intervals[1]?.duration, 80)
        XCTAssertEqual(monitor.intervals[2]?.duration, 140)
    }

    func testMissingCardReplacementNewHostAndGapsDoNotCarryTime() {
        var monitor = GPUIdleMonitor()
        let gpu = GPUIdleMonitor.Reading(index: 1, uuid: "first", utilization: 0)
        let replacement = GPUIdleMonitor.Reading(index: 1, uuid: "second", utilization: 0)
        for second in stride(from: 0, through: 175, by: 5) {
            monitor.update(hostname: "A", time: Double(second), readings: [gpu])
        }
        monitor.update(hostname: "A", time: 185, readings: [gpu])
        XCTAssertEqual(monitor.intervals[1]?.duration, 0)
        monitor.update(hostname: "A", time: 190, readings: [replacement])
        XCTAssertEqual(monitor.intervals[1]?.duration, 0)
        monitor.update(hostname: "B", time: 195, readings: [replacement])
        XCTAssertEqual(monitor.intervals[1]?.duration, 0)
        monitor.update(hostname: "B", time: 200, readings: [])
        XCTAssertTrue(monitor.intervals.isEmpty)
        monitor.update(hostname: "B", time: 205, readings: [replacement])
        monitor.update(hostname: "B", time: 201, readings: [replacement])
        XCTAssertEqual(monitor.intervals[1]?.duration, 0)
        monitor.interrupt()
        XCTAssertTrue(monitor.intervals.isEmpty)
    }

    private func decode(connected: Bool, age: Int?) throws -> DashboardReply {
        let json = """
        {"connected": \(connected), "snapshot_age": \(age.map(String.init) ?? "null"),
         "data": {"hostname": "gpu-server", "detail_user": "trainer", "sample_time": 1765000000,
          "gpus": [{"index": 0, "available": true, "busy": true, "util": 43.5, "temp": null,
                    "compute_users": ["trainer", "other"], "processes": [
                    {"pid": 1, "user": "gdm", "type": "G"}, {"pid": 2, "user": "trainer", "type": "C"},
                    {"pid": 3, "user": "other", "type": "C+G"}]}],
          "jobs": [{"method": "MFTG", "scene": "Truck", "owner": "trainer", "status": "running",
                    "stage": "train", "phase": "thermal", "total_steps": 60000},
                   {"method": "MFTG", "scene": "Other", "owner": "other", "status": "running", "stage": "train"},
                   {"method": "MFTG", "scene": "Old", "owner": "trainer", "status": "complete", "stage": "complete"}]}}
        """
        return try JSONDecoder().decode(DashboardReply.self, from: Data(json.utf8))
    }
}
