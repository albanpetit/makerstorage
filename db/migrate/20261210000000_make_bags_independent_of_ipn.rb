# Bags (one component per numbered bag in a coded box) become a storage option
# of their own, usable with any IPN mode, instead of the "box_bag" IPN mode
# that made the part's IPN its bag's code. Organizations on that mode keep
# their bags and switch to incremental IPNs; their parts keep their current
# IPNs until an admin renumbers them (Settings → Reassign IPNs).
class MakeBagsIndependentOfIpn < ActiveRecord::Migration[8.1]
  def up
    add_column :organizations, :bags_enabled, :boolean, default: false, null: false
    add_column :organizations, :bag_separator, :string, default: "-", null: false

    execute <<~SQL.squish
      UPDATE organizations
      SET bags_enabled = 1, bag_separator = ipn_separator, ipn_generation_mode = 'incremental'
      WHERE ipn_generation_mode = 'box_bag'
    SQL
  end

  def down
    execute <<~SQL.squish
      UPDATE organizations
      SET ipn_generation_mode = 'box_bag', ipn_separator = bag_separator
      WHERE bags_enabled = 1
    SQL

    remove_column :organizations, :bag_separator
    remove_column :organizations, :bags_enabled
  end
end
