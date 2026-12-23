require "./spec_helper"

describe HTTP3 do
  it "has a version" do
    HTTP3::VERSION.should_not be_nil
  end
end
