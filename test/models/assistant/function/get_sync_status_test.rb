require "test_helper"

class Assistant::Function::GetSyncStatusTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    @family = @user.family
    @item = SimplefinItem.create!(family: @family, name: "SimpleFIN", access_url: "https://example.com/access")
    @item.update_columns(created_at: 10.days.ago)
    @fn = Assistant::Function::GetSyncStatus.new(@user)
  end

  test "is listed for MCP and chat" do
    assert_includes Assistant.function_classes(@user), Assistant::Function::GetSyncStatus
    assert_equal "get_sync_status", @fn.to_definition[:name]
  end

  test "reports each connection and overall health" do
    @item.syncs.create!(status: "failed", failed_at: 1.hour.ago, created_at: 1.hour.ago, error: "SimpleFIN is still preparing your data")

    result = @fn.call({})

    simplefin = result[:connections].find { |c| c[:id] == @item.id }
    assert_equal "simplefin", simplefin[:provider]
    assert simplefin[:stale]
    assert_nil simplefin[:last_success_at]
    assert_equal "failed", simplefin[:last_attempt][:status]
    assert_equal false, result[:healthy]
    assert_equal 48, result[:stale_after_hours]
    assert result[:connections].any? { |c| c[:provider] == "plaid" }
  end

  test "is healthy when every connection synced recently" do
    @item.syncs.create!(status: "completed", completed_at: 1.hour.ago, created_at: 1.hour.ago)
    PlaidItem.where(family: @family).find_each do |item|
      item.syncs.create!(status: "completed", completed_at: 1.hour.ago, created_at: 1.hour.ago)
    end

    assert_equal true, @fn.call({})[:healthy]
  end

  test "lists only connections the user may manage" do
    member = User.find_by!(family: @family, role: "member")

    ids = Assistant::Function::GetSyncStatus.new(member).call({})[:connections].map { |c| c[:id] }

    assert_not_includes ids, @item.id
  end
end
