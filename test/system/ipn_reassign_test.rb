require "application_system_test_case"

# Moving off the old box & bag numbering: parts whose IPN was their bag's code
# get references from the organization's numbering, and stay in their bags.
class IpnReassignSystemTest < ApplicationSystemTestCase
  setup do
    @user = create_user
    @org = @user.organizations.first
    @org.update!(ipn_generation_mode: "manual", bags_enabled: true)
    box = create_storage_location(organization: @org, name: "Box A", location_type: "box", code: "A")
    @bag = box.add_bags!(1).first
    @in_bag = create_part(organization: @org, name: "NE555 timer", ipn: "A-1")
    @elsewhere = create_part(organization: @org, name: "LM358 op-amp", ipn: "MS-00002")
    @org.stock_movements.create!(part: @in_bag, storage_location: @bag, movement_type: "in", quantity_delta: 5)
    @org.update!(ipn_generation_mode: "incremental")

    visit new_user_session_path
    fill_in "Email address", with: @user.email
    fill_in "Password", with: "password123"
    click_on "Log in"
    assert_selector "h1", text: "Dashboard", wait: 20
  end

  test "an admin previews the new references before reassigning IPNs" do
    visit settings_path
    click_on "Numbering (IPN)"
    click_on "Preview & reassign"

    within "[role='alertdialog']" do
      assert_text "1 of 2 parts will change"
      assert_text "NE555 timer"
      assert_text "MS-00001"
      assert_no_text "LM358 op-amp"

      click_on "Reassign 1 IPN"
    end

    assert_text "Updated the IPN of 1 part", wait: 20
    assert_equal [ "MS-00001", @bag ], [ @in_bag.reload.ipn, @in_bag.current_bag ]
    assert_equal "MS-00002", @elsewhere.reload.ipn
  end
end
