"""Embed the shared downloader into standalone NAS scripts."""

from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
HELPER = Path(__file__).with_name("github-download.sh")
BRANCH_HELPER = Path(__file__).with_name("github-branches.sh")
SCRIPTS = ("mp-setup-choose.sh", "mp-setup.sh", "update_mp_core.sh")
START = "# BEGIN SHARED GITHUB DOWNLOADER"
END = "# END SHARED GITHUB DOWNLOADER"


def main():
    for name in SCRIPTS:
        path = ROOT / name
        text = path.read_text()
        text = embed(text, HELPER, START, END)
        if name != "update_mp_core.sh":
            text = embed(text, BRANCH_HELPER, "# BEGIN SHARED GITHUB BRANCHES", "# END SHARED GITHUB BRANCHES")
        path.write_text(text)


def embed(text, helper, start_marker, end_marker):
    block = f"{start_marker}\n{helper.read_text().rstrip()}\n{end_marker}"
    start = text.index(start_marker)
    end = text.index(end_marker) + len(end_marker)
    return text[:start] + block + text[end:]


if __name__ == "__main__":
    main()
