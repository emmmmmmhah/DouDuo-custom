import json, os, pathlib

ipa = os.environ["IPA_NAME"]
ver = os.environ["IPA_VERSION"]
bid = os.environ["IPA_BID"]
name = os.environ["IPA_NAME_CN"]
tag = os.environ["RELEASE_TAG"]
sz = (pathlib.Path("dist") / ipa).stat().st_size
dl = f"https://gh-proxy.com/https://github.com/emmmmmmhah/DouDuo-custom/releases/download/{tag}/{ipa}"
d = {
    "name": f"{name}（定制版源）",
    "iconURL": "https://dl.oneduo.app/douduo/app-icon.png",
    "apps": [{
        "name": name,
        "bundleIdentifier": bid,
        "developerName": "Custom",
        "subtitle": "定制版",
        "category": "social",
        "versions": [{
            "version": ver,
            "buildVersion": ver,
            "date": "2026-12-31",
            "downloadURL": dl,
            "size": sz,
        }],
    }],
}
(pathlib.Path("dist") / "source.json").write_text(json.dumps(d, ensure_ascii=False, indent=2), encoding="utf-8")
print("source ok:", dl, sz)
