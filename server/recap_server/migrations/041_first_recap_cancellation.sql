-- Old cancellations have no receipt. Only a new, fenced cancellation can prove the job never sent.
ALTER TABLE first_recap_job ADD COLUMN cancelled_before_send INTEGER CHECK (cancelled_before_send IN (0, 1));
