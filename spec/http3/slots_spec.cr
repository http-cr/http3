require "../spec_helper"

describe HTTP3::Slots do
  it "runs so many at a time, lets as many wait, and refuses more" do
    slots = HTTP3::Slots.new(2)
    started, go = Channel(Int32).new(10), Channel(Nil).new
    results = Array.new(6) do |index|
      slots.take do
        started.send(index)
        go.receive
      end
    end
    results.should eq [true, true, true, true, false, false]
    {receive(started), receive(started)}.to_a.sort.should eq [0, 1]
    select
    when index = started.receive
      fail "#{index} must wait"
    when timeout(20.milliseconds)
    end
    go.send(nil)
    receive(started).should eq 2
    slots.take { started.send(6) }.should be_true
    go.send(nil)
    receive(started).should eq 3
    go.send(nil)
    go.send(nil)
    receive(started).should eq 6
  end
end
