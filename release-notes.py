#!/usr/bin/env python3
"""Release notes for one build, in Markdown (run by `gk3cloud ci`).

    release-notes.py RESULT_JSON REPO SRC_REPO SHA LABEL PREV PUBLISH BRANCH RUN_URL TITLE_OUT > notes.md

RESULT_JSON  the build VM's result.json
REPO         local clone of the source repository
SRC_REPO     owner/name of the source repository on GitHub
SHA          the commit that was built
LABEL        how the build was requested (branch name, usually)
PREV         commit of the previous published build, or ""
PUBLISH      1 when the release is published, 0 when it stays a draft
BRANCH       the source branch whose builds are published
RUN_URL      URL of the workflow run
TITLE_OUT    file that receives the release title

The notes end with a "gk3-commit" marker that the next build reads as PREV.
"""
import json
import re
import subprocess
import sys
import time


def git(repo, *args):
    return subprocess.run(["git", "-C", repo, *args], check=True, capture_output=True,
                          text=True).stdout


def plain(text):
    """Pull request titles are shown as text: no mentions, links, images or HTML."""
    text = re.sub(r"([\\`*_{}\[\]()#+!|~:])", r"\\\1", text)
    return text.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;").replace("@", "&#64;")


def merged_prs(repo, prev, sha):
    out = git(repo, "log", "--first-parent", "--merges", "--format=%H%x1f%s%x1f%b%x1e",
              "%s..%s" % (prev, sha))
    prs = []
    for rec in out.split("\x1e"):
        rec = rec.strip("\n")
        if not rec:
            continue
        _, subject, body = (rec.split("\x1f") + ["", ""])[:3]
        m = re.match(r"Merge pull request #(\d+) from ", subject)
        title = next((line.strip() for line in body.splitlines() if line.strip()), "")
        if m:
            prs.append((int(m.group(1)), title or subject))
        else:
            prs.append((None, subject))
    return prs


def main():
    (result_path, repo, src_repo, sha, label, prev, publish, branch, run_url,
     title_out) = sys.argv[1:11]
    r = json.load(open(result_path))
    src = "https://github.com/" + src_repo
    built = time.gmtime(int(r["build_utc"])) if r.get("build_utc") else time.gmtime()

    with open(title_out, "w") as f:
        f.write("测试构建：%s@%s（%s）" % (label, sha[:7], time.strftime("%Y-%m-%d", built)))

    out = []
    out.append("gaokun-android提交：[`%s`](%s/commit/%s)（%s）  " % (sha[:12], src, sha, label))
    out.append("构建时间：%s UTC" % time.strftime("%Y-%m-%d %H:%M", built))
    out.append("")
    out.append("此构建尚未经过上机测试。安装方法参见gaokun-android安装说明的"
               "[系统更新](%s/blob/%s/docs/INSTALL.zh-CN.md#系统更新)一节（安装本地更新）。" % (src, branch))
    if r.get("security_patch"):
        out.append("")
        out.append("> 此构建的安全补丁级别为%s。安装后，请勿再安装安全补丁级别更早的版本"
                   "（包括较早的正式版本），否则系统会因降级而无法正常使用。" % r["security_patch"])
    if publish != "1":
        out.append("")
        out.append("该提交尚未合入%s，因此此构建仅以草稿保存。" % branch)
    out.append("")

    if prev:
        prs = merged_prs(repo, prev, sha)
        out.append("### 自上次测试构建以来合并的PR")
        out.append("")
        if prs:
            for num, title in prs:
                if num is None:
                    out.append("- %s" % plain(title))
                else:
                    out.append("- [#%d](%s/pull/%d) %s" % (num, src, num, plain(title)))
        else:
            out.append("自上次测试构建以来没有合并新的PR。")
        out.append("")
        out.append("比较：[`%s...%s`](%s/compare/%s...%s)" % (prev[:7], sha[:7], src, prev, sha))
        out.append("")

    out.append("### 构建信息")
    out.append("")
    k = r.get("kernel") or {}
    if k.get("source") == "built":
        fuzz = k.get("patch_fuzz")
        fuzz_text = "所有补丁均无需模糊匹配" if not fuzz else "%d个补丁需要模糊匹配才能应用" % fuzz
        out.append("- 内核：%s，由构建机从同一提交编译；%s；配置与参考配置相差%s行"
                   % (k.get("release"), fuzz_text, k.get("config_diff_lines")))
    elif k.get("source") == "prebuilt":
        out.append("- 内核：使用预置文件包中的内核")
    g = r.get("gk3boot") or {}
    if g.get("source") == "built":
        out.append("- 统一启动入口：%s，由构建机从同一提交编译" % g.get("version"))
    elif g.get("source") == "prebuilt":
        out.append("- 统一启动入口：%s，使用预置文件包中的版本" % g.get("version"))
    if r.get("inputs"):
        out.append("- 预置文件包：%s" % r["inputs"])
    timings = dict((s, n) for s, n in r.get("timings") or [])
    total = sum(timings.values())
    if total:
        out.append("- 用时：共%d分钟，其中编译（`m bacon superimage`）%d分钟"
                   % ((total + 59) // 60, (timings.get("build", 0) + 59) // 60))
    c = r.get("ccache") or {}
    if c.get("enabled") and c.get("hit_rate") is not None:
        out.append("- ccache命中率：%.2f%%" % (100 * c["hit_rate"]))
    out.append("- 构建记录：[GitHub Actions运行记录](%s)；完整日志见附件`build.log`" % run_url)
    out.append("")

    out.append("### 文件")
    out.append("")
    out.append("| 文件 | 大小 | SHA256 |")
    out.append("|---|---|---|")
    for f in r.get("files") or []:
        size = ("%.1f MiB" % (f["size"] / 2**20) if f["size"] >= 2**20
                else "%.1f KiB" % (f["size"] / 2**10))
        out.append("| `%s` | %s | `%s` |" % (f["name"], size, f["sha256"]))
    out.append("")
    out.append("<!-- gk3-commit: %s -->" % sha)
    sys.stdout.write("\n".join(out) + "\n")


if __name__ == "__main__":
    main()
