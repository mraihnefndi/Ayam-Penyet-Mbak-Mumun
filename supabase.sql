-- 1. Ambil riwayat transaksi per tanggal (WIB / Asia/Jakarta)
CREATE OR REPLACE FUNCTION public.riwayat_transaksi(p_tanggal date)
RETURNS json
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Harus login dulu';
  END IF;

  RETURN coalesce(
    (
      SELECT json_agg(
        json_build_object(
          'id', t.id,
          'tgl', t.dibuat_pada,
          'metode', t.metode,
          'total', t.total,
          'bayar', t.bayar,
          'kembalian', t.kembalian,
          'items', coalesce(
            (
              SELECT json_agg(
                json_build_object(
                  'id', d.menu_id,
                  'nama', d.nama,
                  'harga', d.harga,
                  'qty', d.qty,
                  'sub', d.subtotal
                )
                ORDER BY d.nama, d.menu_id
              )
              FROM public.detail_transaksi d
              WHERE d.transaksi_id = t.id
            ),
            '[]'::json
          )
        )
        ORDER BY t.dibuat_pada DESC, t.id DESC
      )
      FROM public.transaksi t
      WHERE (t.dibuat_pada AT TIME ZONE 'Asia/Jakarta')::date = p_tanggal
    ),
    '[]'::json
  );
END;
$function$;

-- 2. Edit transaksi (item & metode bayar)
CREATE OR REPLACE FUNCTION public.edit_transaksi(
  p_id bigint,
  p_metode text,
  p_bayar integer,
  p_items jsonb
)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_total integer;
  v_bayar integer;
  v_resolved jsonb;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Harus login dulu';
  END IF;

  IF NOT EXISTS (SELECT 1 FROM public.transaksi WHERE id = p_id) THEN
    RAISE EXCEPTION 'Transaksi tidak ditemukan';
  END IF;

  IF p_metode NOT IN ('Tunai', 'QRIS', 'Transfer') THEN
    RAISE EXCEPTION 'Metode pembayaran tidak valid';
  END IF;

  IF p_items IS NULL OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'Pesanan masih kosong';
  END IF;

  -- Validasi qty dan pastikan menu valid (item lama tetap boleh meski sudah nonaktif)
  IF EXISTS (
    SELECT 1
    FROM jsonb_to_recordset(p_items) AS x(id text, qty integer)
    LEFT JOIN public.detail_transaksi d
      ON d.transaksi_id = p_id AND d.menu_id = x.id
    LEFT JOIN public.menu m
      ON m.id = x.id
    WHERE x.id IS NULL
       OR x.qty IS NULL
       OR x.qty < 1
       OR (d.menu_id IS NULL AND (m.id IS NULL OR NOT m.aktif))
  ) THEN
    RAISE EXCEPTION 'Ada menu yang tidak valid';
  END IF;

  -- Simpan snapshot item sebelum detail lama dihapus
  -- Item lama pakai harga & nama historis supaya cocok dengan total di modal Edit
  SELECT coalesce(
    jsonb_agg(
      jsonb_build_object(
        'menu_id', x.id,
        'nama', coalesce(d.nama, m.nama),
        'harga', coalesce(d.harga, m.harga),
        'qty', x.qty,
        'subtotal', coalesce(d.harga, m.harga) * x.qty
      )
    ),
    '[]'::jsonb
  )
  INTO v_resolved
  FROM (
    SELECT r.id, sum(r.qty)::integer AS qty
    FROM jsonb_to_recordset(p_items) AS r(id text, qty integer)
    GROUP BY r.id
  ) x
  LEFT JOIN LATERAL (
    SELECT dt.nama, dt.harga
    FROM public.detail_transaksi dt
    WHERE dt.transaksi_id = p_id AND dt.menu_id = x.id
    LIMIT 1
  ) d ON true
  LEFT JOIN public.menu m ON m.id = x.id;

  SELECT coalesce(sum((item->>'subtotal')::integer), 0)
  INTO v_total
  FROM jsonb_array_elements(v_resolved) AS item;

  v_bayar := CASE WHEN p_metode = 'Tunai' THEN coalesce(p_bayar, 0) ELSE v_total END;
  IF v_bayar < v_total THEN
    RAISE EXCEPTION 'Uang diterima kurang';
  END IF;

  UPDATE public.transaksi
  SET metode = p_metode,
      total = v_total,
      bayar = v_bayar,
      kembalian = v_bayar - v_total
  WHERE id = p_id;

  DELETE FROM public.detail_transaksi
  WHERE transaksi_id = p_id;

  INSERT INTO public.detail_transaksi (transaksi_id, menu_id, nama, harga, qty, subtotal)
  SELECT p_id, x.menu_id, x.nama, x.harga, x.qty, x.subtotal
  FROM jsonb_to_recordset(v_resolved) AS x(
    menu_id text,
    nama text,
    harga integer,
    qty integer,
    subtotal integer
  );

  RETURN json_build_object(
    'id', p_id,
    'total', v_total,
    'bayar', v_bayar,
    'kembalian', v_bayar - v_total
  );
END;
$function$;

-- 3. Hapus transaksi beserta detail itemnya
CREATE OR REPLACE FUNCTION public.hapus_transaksi(p_id bigint)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_deleted_id bigint;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Harus login dulu';
  END IF;

  DELETE FROM public.detail_transaksi
  WHERE transaksi_id = p_id;

  DELETE FROM public.transaksi
  WHERE id = p_id
  RETURNING id INTO v_deleted_id;

  IF v_deleted_id IS NULL THEN
    RAISE EXCEPTION 'Transaksi tidak ditemukan';
  END IF;

  RETURN json_build_object('deleted', true, 'id', v_deleted_id);
END;
$function$;

-- 4. Atur hak akses khusus user yang sudah login & reload schema cache
REVOKE EXECUTE ON FUNCTION public.riwayat_transaksi(date) FROM public, anon;
REVOKE EXECUTE ON FUNCTION public.edit_transaksi(bigint, text, integer, jsonb) FROM public, anon;
REVOKE EXECUTE ON FUNCTION public.hapus_transaksi(bigint) FROM public, anon;

GRANT EXECUTE ON FUNCTION public.riwayat_transaksi(date) TO authenticated;
GRANT EXECUTE ON FUNCTION public.edit_transaksi(bigint, text, integer, jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.hapus_transaksi(bigint) TO authenticated;

NOTIFY pgrst, 'reload schema';
