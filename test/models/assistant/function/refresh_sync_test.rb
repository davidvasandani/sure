require "test_helper"

class Assistant::Function::RefreshSyncTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  setup do
    @user = users(:family_admin)
    @family = @user.family
    @item = SimplefinItem.create!(family: @family, name: "SimpleFIN", access_url: "https://example.com/access")
    @fn = Assistant::Function::RefreshSync.new(@user)
  end

  test "queues a sync for one connection" do
    assert_difference -> { @item.syncs.count }, 1 do
      assert_enqueued_with(job: SyncJob) do
        result = @fn.call({ "connection_id" => @item.id })

        assert result[:success]
        assert_equal false, result[:coalesced]
        assert_equal @item.syncs.ordered.first.id, result[:sync_id]
      end
    end
  end

  test "reuses a sync started in the last few minutes" do
    existing = @item.syncs.create!(status: "syncing", created_at: 1.minute.ago)

    assert_no_difference -> { @item.syncs.count } do
      result = @fn.call({ "connection_id" => @item.id })

      assert result[:coalesced]
      assert_equal existing.id, result[:sync_id]
    end
  end

  test "reuses a running import older than five minutes" do
    running = @item.syncs.create!(status: "syncing", created_at: 20.minutes.ago)

    assert_no_difference -> { Sync.count } do
      result = @fn.call({ "connection_id" => @item.id, "provider" => "simplefin" })

      assert result[:coalesced]
      assert_equal running.id, result[:sync_id]
    end
  end

  test "a family-wide refresh waits for a running connection import" do
    running = @item.syncs.create!(status: "syncing", created_at: 20.minutes.ago)

    assert_no_difference -> { Sync.count } do
      result = @fn.call({})

      assert_equal "busy", result[:error]
      assert_equal running.id, result[:sync_id]
    end
  end

  test "a member's sync all waits for an import they cannot see, without naming it" do
    @item.syncs.create!(status: "syncing", created_at: 10.minutes.ago)
    member = User.find_by!(family: @family, role: "member")

    result = Assistant::Function::RefreshSync.new(member).call({})

    assert_equal "busy", result[:error]
    assert_not_includes result[:message], "SimpleFIN"
    assert_nil result[:sync_id]
  end

  test "a provider without a connection id is refused" do
    assert_no_difference -> { Sync.count } do
      assert_equal "invalid_arguments", @fn.call({ "provider" => "plaid" })[:error]
      assert_equal "invalid_arguments", @fn.call({ "connection_id" => "" })[:error]
      assert_equal "invalid_arguments", @fn.call({ "connectionId" => @item.id })[:error]
      assert_equal "invalid_arguments", @fn.call({ "provider" => "" })[:error]
    end
  end

  test "syncs the whole family without a connection id" do
    assert_difference -> { @family.syncs.count }, 1 do
      result = @fn.call({})

      assert result[:success]
      assert_equal "all connections", result[:target]
    end
  end

  test "refuses a connection of another family" do
    other = Family.create!(name: "Other", currency: "USD", locale: "en", country: "US", timezone: "UTC")
    foreign = SimplefinItem.create!(family: other, name: "Theirs", access_url: "https://example.com/other")

    assert_no_difference -> { Sync.count } do
      result = @fn.call({ "connection_id" => foreign.id })

      assert_equal false, result[:success]
      assert_equal "not_found", result[:error]
    end
  end

  test "a member cannot refresh an admin-only connection" do
    member = User.find_by!(family: @family, role: "member")

    result = Assistant::Function::RefreshSync.new(member).call({ "connection_id" => @item.id })

    assert_equal "not_found", result[:error]
  end

  test "a Plaid connection syncs the way its Sync button does" do
    plaid = plaid_items(:one)
    PlaidItem.any_instance.expects(:request_transactions_refresh_later).once
    PlaidItem.any_instance.expects(:sync_later_with_follow_up).once

    result = @fn.call({ "connection_id" => plaid.id, "provider" => "plaid" })

    assert result[:success], result.inspect
    assert_equal plaid.syncs.ordered.first.id, result[:sync_id]
  end

  test "an id shared by two providers needs the provider" do
    plaid = plaid_items(:one)
    clash = SimplefinItem.create!(id: plaid.id, family: @family, name: "Same id", access_url: "https://example.com/x")

    result = @fn.call({ "connection_id" => clash.id })
    assert_equal "ambiguous", result[:error]

    assert_difference -> { clash.syncs.count }, 1 do
      assert @fn.call({ "connection_id" => clash.id, "provider" => "simplefin" })[:success]
    end
  end

  test "is not offered to guests" do
    guest = User.find_by!(role: "guest")

    assert_not_includes Assistant.function_classes(guest), Assistant::Function::RefreshSync
    assert_includes Assistant.function_classes(guest), Assistant::Function::GetSyncStatus
    assert_includes Assistant.function_classes(@user), Assistant::Function::RefreshSync
  end
end
