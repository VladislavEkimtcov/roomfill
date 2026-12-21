"""Exercises LoadMonitor: 8 s of full CPU load from 4 busy processes -> must yield, then resume."""
import sys, time, multiprocessing as mp, logging
sys.path.insert(0, __import__("os").path.join(__import__("os").path.dirname(__import__("os").path.abspath(__file__)), "..", "src", "sidecar"))
import roomfill_ai as R
def burn(sec):
    t = time.time()
    while time.time() - t < sec: pass
if __name__ == "__main__":
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(message)s")
    print("steam RunningAppID:", R.steam_running_app())
    mon = R.LoadMonitor(); mon.start(); time.sleep(3)
    print("baseline: yielding", mon.yielding, "vlc_active", mon.vlc_active)
    ps = [mp.Process(target=burn, args=(8,)) for _ in range(4)]; [p.start() for p in ps]
    seen = False
    for i in range(18):
        time.sleep(1); seen |= mon.yielding
        print(f"t={i+1:2d}s yielding={mon.yielding} reason='{mon.reason}'")
    [p.join() for p in ps]
    print("RESULT:", "PASS" if seen and not mon.yielding else "FAIL", "(yielded under load, resumed after)")
