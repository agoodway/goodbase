defmodule GoodBase.Webhooks.SignatureTest do
  use ExUnit.Case, async: true

  alias GoodBase.Webhooks.Signature

  # The reference vector from standard-webhooks/standard-webhooks,
  # libraries/javascript/src/webhook.test.ts ("sign function works").
  @secret "whsec_MfKQ9r8GKYqrTwjUPD8ILPZIo2LaLaSw"
  @id "msg_p5jXN8AQM9LWM0D4loKWxJek"
  @timestamp 1_614_265_330
  @body ~s({"test": 2432232314})
  @expected "v1,g0hM9SsE+OTPJTGt/tmIKtSyZlE3uFJELVlNIOLJ1OE="

  test "matches the Standard Webhooks reference vector" do
    assert Signature.header([@secret], @id, @timestamp, @body) == @expected
    assert Signature.verify(@expected, @secret, @id, @timestamp, @body)
  end

  test "fails on any change to the id, timestamp or body" do
    header = Signature.header([@secret], @id, @timestamp, @body)
    refute Signature.verify(header, @secret, @id <> "x", @timestamp, @body)
    refute Signature.verify(header, @secret, @id, @timestamp + 1, @body)
    refute Signature.verify(header, @secret, @id, @timestamp, @body <> " ")
  end

  test "two secrets give two signatures, each verifying on its own" do
    other = "whsec_" <> Base.encode64(:crypto.strong_rand_bytes(32))
    header = Signature.header([@secret, other], @id, @timestamp, @body)

    assert [@expected, "v1," <> _] = String.split(header, " ")
    assert Signature.verify(header, @secret, @id, @timestamp, @body)
    assert Signature.verify(header, other, @id, @timestamp, @body)

    stranger = "whsec_" <> Base.encode64(:crypto.strong_rand_bytes(32))
    refute Signature.verify(header, stranger, @id, @timestamp, @body)
  end

  test "ignores signatures of other versions" do
    "v1," <> sig = @expected
    refute Signature.verify("v2," <> sig, @secret, @id, @timestamp, @body)
  end
end
