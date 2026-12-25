require "../spec_helper"

describe HTTP3::StreamLog do
  it "knows which streams are missing" do
    log = HTTP3::StreamLog.new
    log.complete?.should be_true
    log.expected?(0).should be_true
    log.add(8)
    log.next_id.should eq 12
    {0, 4, 12, 400}.each { |id| log.expected?(id.to_u64).should be_true }
    log.expected?(8).should be_false
    log.complete?.should be_false
    log.add(4)
    # It does not go backwards.
    log.next_id.should eq 12
    log.expected?(4).should be_false
    log.complete?.should be_false
    log.add(0)
    log.complete?.should be_true
    log.add(12)
    log.next_id.should eq 16
    log.complete?.should be_true
  end
end
