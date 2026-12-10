require "application_system_test_case"

# The order line "Storage for …" dialog (split received units across zones):
# it must fit the screen on a tablet and a phone, French copy included, and
# can open a new bag in a box (box & bag numbering) without leaving the order.
class OrderAllocationDialogTest < ApplicationSystemTestCase
  IPAD_LANDSCAPE = [ 1180, 820 ].freeze
  IPAD_PORTRAIT = [ 820, 1180 ].freeze
  PHONE = [ 390, 844 ].freeze

  setup do
    @user = create_user
    @user.update!(locale: "fr")
    @org = @user.organizations.first
    @org.update!(bags_enabled: true)
    @box = create_storage_location(organization: @org, name: "Boîte A", location_type: "box", code: "A")
    @box.add_bags!(3)
    @part = create_part(organization: @org, name: "CC0402KRX7R9BB104", mpn: "CC0402KRX7R9BB104", skip_bag_claim: true)
    @order = create_order(organization: @org, reference: "PO-IPAD")
    @line = @order.order_lines.create!(part: @part, quantity: 100, unit_price: 0.037)

    visit new_user_session_path
    # The sign-in page follows the browser (English); the app then the profile.
    fill_in "Email address", with: @user.email
    fill_in "Password", with: "password123"
    click_on "Log in"
    assert_selector "h1", text: "Tableau de bord", wait: 20
  end

  teardown do
    current_window.resize_to(1400, 1400)
  end

  def open_dialog
    visit order_path(@order)
    click_on "Choisir les zones…"
    assert_selector "[role='dialog']", text: "Rangement de"
  end

  # Every control of the dialog lies inside the dialog, and the dialog inside
  # the window.
  def assert_dialog_fits
    overflow = evaluate_script(<<~JS)
      (() => {
        const dialog = document.querySelector("[role='dialog']")
        const box = dialog.getBoundingClientRect()
        const out = []
        if (box.left < 0 || box.right > window.innerWidth + 0.5) out.push("dialog")
        dialog.querySelectorAll("button, input, span, p, h2").forEach((el) => {
          const r = el.getBoundingClientRect()
          if (r.width > 0 && (r.right > box.right + 0.5 || r.left < box.left - 0.5)) out.push(el.textContent.trim() || el.tagName)
        })
        return out
      })()
    JS
    assert_empty overflow
  end

  [ [ "iPad landscape", IPAD_LANDSCAPE ], [ "iPad portrait", IPAD_PORTRAIT ], [ "phone", PHONE ] ].each do |label, size|
    test "the dialog fits on an #{label}" do
      current_window.resize_to(*size)
      open_dialog
      assert_dialog_fits

      within("[role='dialog']") { click_on "Ajouter une zone" }
      assert_dialog_fits
    end
  end

  test "a new bag can be opened in a box and receives the split" do
    current_window.resize_to(*IPAD_LANDSCAPE)
    open_dialog

    within("[role='dialog']") { find("[data-slot='combobox-trigger']", text: "Choisir une zone").click }
    find("[role='option']", text: "Nouveau sachet A-4").click

    within("[role='dialog']") do
      assert_selector "[data-slot='combobox-trigger']", text: "Bag A-4"
      click_on "Ajouter une zone"
      all("[data-slot='combobox-trigger']").last.click
    end
    # The next new bag in that box follows the one just added.
    assert_selector "[role='option']", text: "Nouveau sachet A-5"
    find("[role='option']", text: "Bag A-2").click

    within("[role='dialog']") do
      inputs = all("input[type='number']")
      inputs[0].fill_in(with: "60")
      inputs[1].fill_in(with: "40")
      click_on "Enregistrer la répartition"
    end
    assert_no_selector "[role='dialog']"

    bag = @box.children.bags.find_by!(position: 4)
    assert_equal "A-4", bag.code
    assert_equal({ bag.id => 60, @box.children.bags.find_by!(position: 2).id => 40 },
                 @line.reload.allocations.to_h { |a| [ a.storage_location_id, a.quantity ] })
  end

  test "fill from bags sets each line to the bag its component is in" do
    bagged = create_part(organization: @org, name: "RC0402FR-0710KL") # takes the first free bag, A-1
    @order.order_lines.create!(part: bagged, quantity: 50)
    current_window.resize_to(*IPAD_LANDSCAPE)
    visit order_path(@order)

    click_on "Remplir depuis les sachets"

    assert_text "1 ligne rangée dans le sachet de son composant. 1 ligne n’a pas de composant en sachet."
    assert_text "Bag A-1"
    assert_equal [ bagged.bag_id ], @order.order_lines.find_by!(part: bagged).allocations.map(&:storage_location_id)
  end

  test "new bags gives every component without a bag its own bag in one go" do
    box_b = create_storage_location(organization: @org, name: "Boîte B", location_type: "box", code: "B")
    box_b.add_bags!(2)
    second = create_part(organization: @org, name: "RC0402FR-0731K6L", skip_bag_claim: true)
    @order.order_lines.create!(part: second, quantity: 50)
    current_window.resize_to(*IPAD_LANDSCAPE)
    visit order_path(@order)

    click_on "Nouveaux sachets…"
    within("[role='dialog']") do
      find("#new-bags-box").click
    end
    find("[role='option']", text: "Boîte B").click
    within("[role='dialog']") do
      assert_text(/2 nouveaux sachets.: B-3 à B-4/)
      click_on "Ajouter 2 sachets"
    end

    assert_text "2 nouveaux sachets ajoutés à Boîte B"
    assert_equal %w[B-3 B-4], [ @part.reload.current_bag.code, second.reload.current_bag.code ]
    assert_equal [ @part.bag_id ], @line.allocations.reload.map(&:storage_location_id)
  end
end
