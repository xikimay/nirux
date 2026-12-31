import glob, json, os, sys, time

# Throwaway: prints the xctest crash reports newer than argv[1].
since, folder = float(sys.argv[1]), os.path.expanduser("~/Library/Logs/DiagnosticReports")
found = []
for _ in range(60):
    found = [p for p in glob.glob(folder + "/xctest*.ips") + glob.glob(folder + "/Retired/xctest*.ips") if os.path.getmtime(p) >= since]
    if found: break
    time.sleep(1)
print("CRASH reports:", len(found), "others:", os.listdir(folder)[-10:] if os.path.isdir(folder) else "no folder")
for path in found[-3:]:
    try:
        body = json.loads(open(path).read().split("\n", 1)[1])
        images = body["usedImages"]
        print("CRASH", os.path.basename(path), "pid", body.get("pid"), body.get("exception"), body.get("termination"), "asi", body.get("asi"))
        threads = body["threads"]
        order = [body["faultingThread"]] + [i for i in range(len(threads)) if i != body["faultingThread"]]
        for i in order[:25]:
            thread = threads[i]
            print("CRASH thread", i, "FAULTING" if thread.get("triggered") else "", thread.get("queue"), thread.get("name"))
            for frame in thread["frames"][:45 if i == order[0] else 12]:
                print("CRASH   ", images[frame["imageIndex"]].get("name"), frame.get("symbol"), frame.get("symbolLocation"), frame.get("sourceFile"), frame.get("sourceLine"))
    except Exception as error:
        print("CRASH unreadable", path, error)
