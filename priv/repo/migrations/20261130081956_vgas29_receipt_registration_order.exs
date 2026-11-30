defmodule VoelgoedAi.Repo.Migrations.Vgas29ReceiptRegistrationOrder do
  use Ecto.Migration

  def up do
    execute("CREATE SEQUENCE inbound_event_registration_order AS bigint CACHE 1")

    # Set the default after adding the column so existing receipts stay unnumbered.
    alter table(:inbound_events) do
      add(:registration_order, :bigint)
    end

    execute(
      "ALTER SEQUENCE inbound_event_registration_order OWNED BY inbound_events.registration_order"
    )

    execute("""
    ALTER TABLE inbound_events ALTER COLUMN registration_order
    SET DEFAULT nextval('inbound_event_registration_order'::regclass)
    """)
  end

  def down do
    execute("LOCK TABLE inbound_events IN ACCESS EXCLUSIVE MODE")

    execute("""
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM inbound_events WHERE registration_order IS NOT NULL) THEN
        RAISE EXCEPTION 'rollback would remove persisted receipt registration order';
      END IF;
    END;
    $$;
    """)

    alter table(:inbound_events) do
      remove(:registration_order)
    end
  end
end
