"""Serve a local GPUBoard preview with synthetic data and no SSH or push service."""
from http.server import ThreadingHTTPServer
import time

from monitor_web_thermal import Handler


def example_snapshot():
    jobs = [
        dict(scene="Cityscapes", method="SegFormer", gpu="0", unit="epoch",
             step=36, total_steps=50, loss=0.0832),
        dict(scene="Studio Loft", method="3D Gaussian Splatting", gpu="2", unit="iteration",
             step=12600, total_steps=30000, loss=0.0417),
    ]
    devices = []
    for index, utilization in enumerate((87, 0, 94, 0)):
        job = next((item for item in jobs if item["gpu"] == str(index)), None)
        used = (15616, 12, 10368, 12)[index]
        processes = []
        if job:
            pid = 1200 + index
            job.update(task_id=f"demo-{index}", owner="demo", pid=pid, gpu_indices=[index],
                       status="running", stage="train", phase=None, age=4, elapsed_s=1800,
                       iteration=job["step"], iterations=job["total_steps"],
                       percent=job["step"] * 100 / job["total_steps"])
            processes.append(dict(pid=pid, name="python", user="demo", type="C", used=used))
        devices.append(dict(index=index, uuid=f"demo-{index}", name="NVIDIA GeForce RTX 4090",
                            util=utilization, used=used, total=24576, temp=63 if job else 31,
                            power=312 if job else 9, power_limit=450, available=True, busy=bool(job),
                            processes=processes, compute_users=["demo"] if job else []))
    return dict(hostname="gpu-demo", sample_time=time.time(), gpu_available=True, gpus=devices,
                detail_user="demo", own_compute_processes=len(jobs), jobs=jobs, running=len(jobs),
                percent=None, steps=None, total_steps=None, load_1m=6.8, disk_gib=512,
                memory={"MemTotal": 128, "MemAvailable": 96})


class Preview:
    @staticmethod
    def read():
        return dict(connected=True, snapshot_age=0, data=example_snapshot())


if __name__ == "__main__":
    # An ephemeral loopback port cannot replace the live dashboard on 8765.
    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        server.collector = Preview()
        print(f"GPUBoard · 模拟数据 · http://127.0.0.1:{server.server_port}/tasks", flush=True)
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass
