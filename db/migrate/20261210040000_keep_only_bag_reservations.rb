# Numbered bags: a bag now belongs to what it holds (stock, lent units, an
# open order's allocation), and `parts.bag_id` only reserves an empty bag for a
# part waiting for its first units. Pointers left on parts that have received
# stock since they took their bag, or ever had stock in it, are cleared: their
# bags are read from their stock now, and an emptied one is free.
class KeepOnlyBagReservations < ActiveRecord::Migration[8.1]
  def up
    execute <<~SQL.squish
      UPDATE parts SET bag_id = NULL, bag_assigned_at = NULL
      WHERE bag_id IS NOT NULL
        AND EXISTS (SELECT 1 FROM stock_movements sm
                    WHERE sm.part_id = parts.id AND sm.quantity_delta > 0
                      AND (sm.storage_location_id = parts.bag_id OR parts.bag_assigned_at IS NULL
                           OR sm.created_at >= parts.bag_assigned_at))
    SQL
  end

  def down
    # Pointers can't be told back from stock; nothing to restore.
  end
end
