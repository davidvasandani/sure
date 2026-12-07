require "test_helper"

class SyncHealthTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @item = SimplefinItem.create!(family: @family, name: "SimpleFIN", access_url: "https://example.com/access")
    @item.update_columns(created_at: 10.days.ago)
  end

  test "a connection whose last success is older than 48 hours is stale" do
    @item.syncs.create!(status: "completed", completed_at: 3.days.ago, created_at: 3.days.ago)
    @item.syncs.create!(status: "failed", failed_at: 1.hour.ago, created_at: 1.hour.ago, error: "Failed to fetch accounts: 307 Temporary Redirect")

    connection = SyncHealth.new(@family).find_connection(@item.id)

    assert connection.stale
    assert_equal "simplefin", connection.provider
    assert_equal "failed", connection.last_attempt[:status]
    assert_match(/307/, connection.last_attempt[:error])
    assert_in_delta 72, connection.hours_since_success, 0.5
    assert_includes SyncHealth.stale_connections.map(&:id), @item.id
  end

  test "a recent success is healthy even after a failed attempt" do
    @item.syncs.create!(status: "completed", completed_at: 30.hours.ago, created_at: 30.hours.ago)
    @item.syncs.create!(status: "failed", failed_at: 1.hour.ago, created_at: 1.hour.ago)

    connection = SyncHealth.new(@family).find_connection(@item.id)

    assert_not connection.stale
    assert_not_includes SyncHealth.stale_connections.map(&:id), @item.id
  end

  test "a connection that never succeeded is stale once older than 48 hours" do
    assert SyncHealth.new(@family).find_connection(@item.id).stale

    @item.update_columns(created_at: 1.hour.ago)
    assert_not SyncHealth.new(@family).find_connection(@item.id).stale
  end

  test "connections scheduled for deletion are ignored" do
    @item.update_columns(scheduled_for_deletion: true)

    assert_nil SyncHealth.new(@family).find_connection(@item.id)
    assert_not_includes SyncHealth.stale_connections.map(&:id), @item.id
  end

  test "per-account provider errors are reported with the latest attempt" do
    @item.syncs.create!(status: "completed", completed_at: 1.hour.ago, created_at: 1.hour.ago,
      sync_stats: { "errors" => [ { "name" => "Checking", "message" => "Reauthenticate at the bank", "category" => "auth" } ] })

    attempt = SyncHealth.new(@family).find_connection(@item.id).last_attempt

    assert_equal "Reauthenticate at the bank", attempt[:errors].first["message"]
  end

  test "connections of other families are not listed" do
    other = Family.create!(name: "Other", currency: "USD", locale: "en", country: "US", timezone: "UTC")

    assert_nil SyncHealth.new(other).find_connection(@item.id)
  end

  test "a connection that needs reauthentication still counts" do
    @item.syncs.create!(status: "completed", completed_at: 5.days.ago, created_at: 5.days.ago)
    SimplefinItem.stubs(:syncable).returns(SimplefinItem.none)

    assert_includes SyncHealth.stale_connections.map(&:id), @item.id
  end

  test "a connection that cannot sync and never has is not stale" do
    SimplefinItem.stubs(:syncable).returns(SimplefinItem.none)

    assert_not_includes SyncHealth.stale_connections.map(&:id), @item.id
  end

  test "a connection that tried and lost its session is stale" do
    @item.syncs.create!(status: "failed", failed_at: 5.days.ago, created_at: 5.days.ago)
    SimplefinItem.stubs(:syncable).returns(SimplefinItem.none)

    assert_includes SyncHealth.stale_connections.map(&:id), @item.id
  end

  test "an abandoned sync does not count as running" do
    @item.syncs.create!(status: "syncing", created_at: 2.hours.ago)

    assert_not SyncHealth.new(@family).find_connection(@item.id).syncing
  end

  test "with nothing linked, balances-only discovery is a success" do
    @item.syncs.create!(status: "completed", completed_at: 1.hour.ago, created_at: 1.hour.ago, sync_stats: { "balances_only" => true })

    assert_not SyncHealth.new(@family).find_connection(@item.id).stale
  end

  test "with accounts linked, a balances-only run is not a success" do
    SimplefinItem.any_instance.stubs(:accounts).returns([ Account.first ])
    @item.syncs.create!(status: "completed", completed_at: 1.hour.ago, created_at: 1.hour.ago, sync_stats: { "balances_only" => true })

    connection = SyncHealth.new(@family).find_connection(@item.id)

    assert_nil connection.last_success_at
    assert connection.stale
    assert_equal "completed", connection.last_attempt[:status]
  end

  test "a sync that started recently after a long queue wait is running" do
    @item.syncs.create!(status: "syncing", created_at: 2.hours.ago, syncing_at: 2.minutes.ago)

    assert SyncHealth.new(@family).find_connection(@item.id).syncing
  end

  test "an expired session shows as requires_update" do
    SimplefinItem.any_instance.stubs(:effective_status).returns("requires_update")

    assert_equal "requires_update", SyncHealth.new(@family).find_connection(@item.id).status
  end
end
