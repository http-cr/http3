require "../spec_helper"

private def datagram(id, content)
  Raw.join(Raw.varint(id // 4), content.to_slice)
end

private def take(queue)
  select
  when data = queue.receive?
    data.try { |bytes| String.new(bytes) } || :closed
  else
    nil
  end
end

describe HTTP3::DatagramRouter do
  it "distributes datagrams among streams" do
    router = HTTP3::DatagramRouter.new(10, early: false)
    first, second = router.open(0), router.open(400)
    router.route(datagram(400, "b"))
    router.route(datagram(0, "a"))
    router.route(datagram(0, ""))
    take(first).should eq "a"
    take(first).should eq ""
    take(first).should be_nil
    take(second).should eq "b"
  end

  it "drops the oldest when there are too many" do
    router = HTTP3::DatagramRouter.new(2, early: false)
    queue = router.open(0)
    %w(a b c).each { |content| router.route(datagram(0, content)) }
    take(queue).should eq "b"
    take(queue).should eq "c"
  end

  it "keeps some for streams to come, if told so" do
    router = HTTP3::DatagramRouter.new(100, early: true)
    router.route(datagram(8, "early"))
    router.open(4)
    take(router.open(8)).should eq "early"

    70.times { |index| router.route(datagram(12, index.to_s)) }
    queue = router.open(12)
    take(queue).should eq "6"
    63.times { take(queue) }
    take(queue).should be_nil

    router = HTTP3::DatagramRouter.new(100, early: false)
    router.route(datagram(8, "early"))
    take(router.open(8)).should be_nil
  end

  it "forgets those of streams that ended" do
    router = HTTP3::DatagramRouter.new(100, early: true)
    queue = router.open(0)
    router.close(0)
    take(queue).should eq :closed
    router.route(datagram(0, "late"))
    take(router.open(0)).should be_nil
  end

  it "ends all queues, also those opened later" do
    router = HTTP3::DatagramRouter.new(100, early: true)
    queue = router.open(0)
    router.close
    take(queue).should eq :closed
    take(router.open(4)).should eq :closed
  end

  it "rejects datagrams that name no possible stream" do
    router = HTTP3::DatagramRouter.new(100, early: true)
    {Bytes.empty, Bytes[0x40], Raw.varint(1_u64 << 60)}.each do |data|
      error = expect_raises(HTTP3::ConnectionError) { router.route(data) }
      error.code.should eq HTTP3::ErrorCode::DatagramError.value
    end
    router.route(Raw.varint((1_u64 << 60) - 1))
  end
end
