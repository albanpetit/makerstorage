require "application_system_test_case"

class PartsFiltersTest < ApplicationSystemTestCase
  setup do
    @user = create_user
    @org = @user.organizations.first
    @resistors = create_category(organization: @org, name: "Resistors")
    @leds = create_category(organization: @org, name: "LEDs")
    create_part(organization: @org, category: @resistors, name: "Resistor 0603", package_type: "0603")
    create_part(organization: @org, category: @resistors, name: "Resistor 0805", package_type: "0805")
    create_part(organization: @org, category: @leds, name: "Red LED", package_type: "0805")

    visit new_user_session_path
    fill_in "Email address", with: @user.email
    fill_in "Password", with: "password123"
    click_on "Log in"
    assert_selector "h1", text: "Dashboard", wait: 20
  end

  test "facets are compact menus that toggle values and keep the menu open" do
    visit parts_path
    assert_text "Red LED"

    find("[data-slot='dropdown-menu-trigger']", text: "Package").click
    find("[role='menuitemcheckbox']", text: "0805").click

    assert_text "Package: 0805"
    assert_no_text "Resistor 0603"
    assert_text "Red LED"
    # Still open, so a second value can be picked straight away.
    find("[role='menuitemcheckbox']", text: "0603").click
    assert_text "Package: 0603"
    assert_text "Resistor 0603"
    send_keys :escape

    assert_selector "[data-slot='dropdown-menu-trigger']", text: /Package\s*2/
  end

  test "the category picker searches categories and filters the list" do
    visit parts_path

    find("[data-slot='combobox-trigger']", text: "Categories").click
    find("input[placeholder='Search categories…']").send_keys("led")
    find("[role='option']", text: "LEDs").click

    assert_text "Category: LEDs"
    assert_text "Red LED"
    assert_no_text "Resistor 0805"
    assert_selector "[data-slot='combobox-trigger']", text: "LEDs"
  end
end
