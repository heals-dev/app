# Copyright 2026 milsiz LLC
# SPDX-License-Identifier: Apache-2.0

defmodule Reporter.StripTest do
  use ExUnit.Case, async: true
  alias Reporter.Strip

  test "removes IPv4 and IPv6 addresses" do
    assert Strip.clean("peer 10.42.0.17 answered") == "peer <address> answered"
    assert Strip.clean("from 2a01:4f9:c018:e5da::1 today") == "from <address> today"
  end

  test "removes host names" do
    assert Strip.clean("call checkout.governate.svc now") == "call <host> now"
    assert Strip.clean("on docs.5-222-69-132.sslip.io") == "on <host>"
  end

  test "removes long secret-like runs and key=value secrets" do
    assert Strip.clean("token=abc123") == "token=<removed>"
    assert Strip.clean("value 9f3ac1d0e8b7a6c5d4e3f2a1b0c9d8e7") == "value <removed>"
  end

  test "removes full URLs, with their paths and query strings" do
    assert Strip.clean("posted to https://hooks.example.com/services/T0/B0/abc?token=xyz now") ==
             "posted to <url> now"

    assert Strip.clean("see http://10.0.0.5:8080/api") == "see <url>"
  end

  test "keeps versions and plain words" do
    assert Strip.clean("kubernetes 1.37 with heals 0.1.6, rollback verified") ==
             "kubernetes 1.37 with heals 0.1.6, rollback verified"
  end

  test "nil stays nil" do
    assert Strip.clean(nil) == nil
  end
end
