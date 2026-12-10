#!/usr/bin/env python3
"""Windows store locations and v2-only opencode stores.

On Windows some providers relocate their stores away from the Linux XDG
layout: devin uses %APPDATA%\\devin\\cli, crush uses %LOCALAPPDATA%\\crush.
Newer opencode installs carry only the v2 tables (no legacy `session`
table), which must not break listing.
"""
import importlib.machinery as machinery
import importlib.util
import json
import os
import shutil
import sqlite3
import sys
import tempfile
import unittest
from unittest import mock

import ax_test_support  # noqa: F401

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
AXS_PATH = os.path.join(REPO_ROOT, "axs")
FIXTURES = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fixtures")


def load_ax(home):
    old = os.environ.get("HOME")
    os.environ["HOME"] = home
    try:
        loader = machinery.SourceFileLoader("ax_win_test_mod", AXS_PATH)
        spec = importlib.util.spec_from_loader("ax_win_test_mod", loader,
                                               origin=AXS_PATH)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        return mod
    finally:
        if old is None:
            os.environ.pop("HOME", None)
        else:
            os.environ["HOME"] = old


def win32():
    return mock.patch.object(sys, "platform", "win32")


class TestOpencodeV2OnlyStore(unittest.TestCase):
    """A v2-only store (no legacy `session` table) still lists sessions."""

    @classmethod
    def setUpClass(cls):
        cls._orig_home = os.environ.get("HOME")
        cls.tmp = tempfile.mkdtemp(prefix="ax_test_ocv2only_")
        dbdir = os.path.join(cls.tmp, ".local", "share", "opencode")
        os.makedirs(dbdir)
        dbp = os.path.join(dbdir, "opencode.db")
        con = sqlite3.connect(dbp)
        try:
            con.execute(
                "CREATE TABLE session_v2 (id TEXT PRIMARY KEY, directory TEXT,"
                " title TEXT, parent_id TEXT, time_updated INTEGER)")
            con.execute(
                "CREATE TABLE session_message (session_id TEXT, type TEXT,"
                " data TEXT, time_created INTEGER)")
            con.execute(
                "INSERT INTO session_v2 VALUES"
                " ('oc-v2only', '/home/alice/oc', 'v2 only session', NULL,"
                "  1700000000000)")
            con.execute(
                "INSERT INTO session_message VALUES"
                " ('oc-v2only', 'user', '{\"text\": \"hello v2 only\"}',"
                "  1700000000000)")
            con.commit()
        finally:
            con.close()
        cls.mod = load_ax(cls.tmp)

    @classmethod
    def tearDownClass(cls):
        if cls._orig_home is None:
            os.environ.pop("HOME", None)
        else:
            os.environ["HOME"] = cls._orig_home
        shutil.rmtree(cls.tmp)

    def test_list_v2_only(self):
        rows = self.mod.list_opencode(50, no_cache=True)
        by_id = {r["id"]: r for r in rows}
        self.assertIn("oc-v2only", by_id)
        self.assertEqual(by_id["oc-v2only"]["title"], "v2 only session")

    def test_lookup_v2_only(self):
        row = self.mod._lookup_opencode("oc-v2only")
        self.assertIsNotNone(row)
        self.assertEqual(row["id"], "oc-v2only")

    def test_store_info_v2_only(self):
        info = self.mod.store_info_opencode()
        self.assertTrue(info["ok"])
        self.assertEqual(info["count"], 1)


class TestWindowsDevinPath(unittest.TestCase):
    """On win32 the devin store lives in %APPDATA%\\devin\\cli."""

    @classmethod
    def setUpClass(cls):
        cls._orig_home = os.environ.get("HOME")
        cls.tmp = tempfile.mkdtemp(prefix="ax_test_windevin_")
        # empty HOME: nothing under the Linux path must be found
        cls.home = os.path.join(cls.tmp, "home")
        os.makedirs(cls.home)
        cls.appdata = os.path.join(cls.tmp, "AppData", "Roaming")
        shutil.copytree(os.path.join(FIXTURES, "local", "share", "devin"),
                        os.path.join(cls.appdata, "devin"))
        cls.mod = load_ax(cls.home)

    @classmethod
    def tearDownClass(cls):
        if cls._orig_home is None:
            os.environ.pop("HOME", None)
        else:
            os.environ["HOME"] = cls._orig_home
        shutil.rmtree(cls.tmp)

    def test_list_devin_win32(self):
        env = {"APPDATA": self.appdata}
        with win32(), mock.patch.dict(os.environ, env):
            rows = self.mod.list_devin(50, no_cache=True)
        ids = {r["id"] for r in rows}
        self.assertIn("dev-1", ids)

    def test_transcript_path_win32(self):
        env = {"APPDATA": self.appdata}
        with win32(), mock.patch.dict(os.environ, env):
            p = self.mod._devin_transcript_path("dev-1")
        self.assertTrue(p.startswith(self.appdata))
        self.assertTrue(os.path.exists(p))


class TestWindowsCrushPath(unittest.TestCase):
    """On win32 crush keeps projects.json in %LOCALAPPDATA%\\crush."""

    @classmethod
    def setUpClass(cls):
        cls._orig_home = os.environ.get("HOME")
        cls.tmp = tempfile.mkdtemp(prefix="ax_test_wincrush_")
        cls.home = os.path.join(cls.tmp, "home")
        os.makedirs(cls.home)
        cls.localappdata = os.path.join(cls.tmp, "AppData", "Local")
        src = os.path.join(FIXTURES, "crush", "share", "crush")
        dst = os.path.join(cls.localappdata, "crush")
        shutil.copytree(src, dst)
        # the fixture projects.json carries a placeholder root; rewrite it
        pj = os.path.join(dst, "projects.json")
        with open(pj, encoding="utf-8") as fh:
            d = json.load(fh)
        for pr in d["projects"]:
            pr["data_dir"] = pr["data_dir"].replace("CRUSH_FIXTURE_ROOT", dst)
        with open(pj, "w", encoding="utf-8") as fh:
            json.dump(d, fh)
        cls.mod = load_ax(cls.home)

    @classmethod
    def tearDownClass(cls):
        if cls._orig_home is None:
            os.environ.pop("HOME", None)
        else:
            os.environ["HOME"] = cls._orig_home
        shutil.rmtree(cls.tmp)

    def test_list_crush_win32(self):
        env = {"LOCALAPPDATA": self.localappdata}
        with win32(), mock.patch.dict(os.environ, env):
            rows = self.mod.list_crush(50, no_cache=True)
        self.assertTrue(rows, "no crush sessions found via LOCALAPPDATA")


class TestFzfPipes(unittest.TestCase):
    """fzf subprocess pipes are UTF-8 regardless of console codepage.

    On Windows the default pipe encoding is cp932; any session title
    outside it kills the stdin writer thread and the picker shows
    nothing at all.
    """

    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.mkdtemp(prefix="ax_test_fzf_")
        cls.mod = load_ax(cls.tmp)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.tmp)

    def test_run_fzf_forces_utf8(self):
        with mock.patch.object(self.mod.subprocess, "run") as m:
            self.mod._run_fzf(["fzf"], "x\n", {})
        kw = m.call_args.kwargs
        self.assertEqual(kw.get("encoding"), "utf-8")
        self.assertEqual(kw.get("errors"), "replace")

    def test_self_invoke_win32_uses_python(self):
        with win32():
            s = self.mod._self_invoke()
        self.assertIn("python", os.path.basename(sys.executable).lower())
        self.assertIn(sys.executable, s)
        self.assertIn(self.mod.SELF, s)

    def test_self_invoke_posix_is_self(self):
        self.assertNotIn("preview", self.mod._self_invoke())
        self.assertIn(self.mod.SELF, self.mod._self_invoke())


if __name__ == "__main__":
    unittest.main()
