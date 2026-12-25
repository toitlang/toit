# Copyright (C) 2026 Toit contributors.
import subprocess
from pathlib import Path

from flash import header

out = Path("out")


def extract(name):
    image = out / (name + ".app")
    subprocess.run(
        [
            "../build/host/sdk/bin/toit",
            "tool",
            "firmware",
            "-e",
            out / (name + ".envelope"),
            "extract",
            "--format",
            "binary",
            "-o",
            image,
        ],
        check=True,
    )
    print(name, header(image), flush=True)


for engine in ("native", "toit"):
    for layout in ("local", "remote", "dynamic"):
        extract(engine + "-" + layout + "3")
for bundle in ["common", "all", "web"]:
    for style in ["local", "remote", "dynamic"]:
        app = (
            bundle + "-local"
            if style == "local"
            else ("toit" if bundle == "web" else "native") + "-" + style
        )
        if style == "local":
            base = bundle + "-local"
        else:
            base = bundle + "-provider"
            if style == "dynamic":
                base = bundle + "-ondemand"
                mode = "n" if bundle == "web" else "y"
                subprocess.run(
                    [
                        "../build/host/sdk/bin/toit",
                        "tool",
                        "firmware",
                        "-e",
                        out / mode / "firmware.envelope",
                        "container",
                        "install",
                        "--trigger=none",
                        "-o",
                        out / (base + ".envelope"),
                        "handshaker",
                        out / (bundle + "-provider.snapshot"),
                    ],
                    check=True,
                )
        for i in range(2 if style == "local" else 1, 3):
            new = bundle + "-" + style + str(i)
            subprocess.run(
                [
                    "../build/host/sdk/bin/toit",
                    "tool",
                    "firmware",
                    "-e",
                    out / (base + ".envelope"),
                    "container",
                    "install",
                    "--trigger=none",
                    "-o",
                    out / (new + ".envelope"),
                    "app" + str(i),
                    out / (app + ".snapshot"),
                ],
                check=True,
            )
            extract(new)
            base = new
