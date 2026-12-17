-- WFA update: job listings can be marked "Master's or higher" (only master's, MBA, or PhD students can apply). Freshmen
-- through seniors don't see those on the Jobs page or in the job emails unless they ask to.
-- Also marks the ones already on the site. Run once in Supabase -> SQL Editor. Safe to run again.
alter table public.job_postings add column if not exists masters_only boolean not null default false;

-- Listings on the site as of December 16, 2026, checked one by one. Ones open to undergrads too are left alone.
update public.job_postings set masters_only = true where id in (
  'b98b873c-29ab-47b7-ab6f-332759cdf1f5',
  '716f878c-0ffb-4530-8802-9cf20465a1a2',
  '8cd4175a-ceb6-4a50-bc77-4e7ac0617bab',
  'f1d873cd-e424-4454-a28b-52fe40d9c6a4',
  'af0ecc86-7c2d-444e-ac9d-de81ae0aa1ba',
  '5af1e270-c598-4521-b544-3736b05267a1',
  'abc579c1-c208-45ce-a453-78f632c4e475',
  'f33cbce5-4dfd-4e07-a0ea-2394df9b165f',
  '829f9957-d274-4c97-9dcf-3fb21a9a184e',
  '7e36a669-95a6-40cb-b966-aca073a63efe',
  'ad225aa6-e075-4092-9fcc-78f7b8fdc99d',
  '40b9d0e5-1511-4aa7-8e26-6e83cec0fd22',
  'c21bb617-19d1-49f3-8371-4749678e1758',
  '00be672f-9409-4ab1-aa08-061b8af74ad1',
  '2d96170b-e52d-4f12-a009-f28d5b451525',
  '275aa14c-4942-49f2-949d-7e2fa99475fa',
  '6bf02139-5f29-4376-b461-6849faafb41e',
  'dda338cf-ae6e-48f4-a5c0-e143ca0fab5a',
  '87acb6ff-f037-49cc-9159-a2898928ff86',
  '7f104d17-e42d-4715-bcca-a47ac5a7bcdf',
  '6361a139-7d04-4bb1-ae3e-680a9be2875c',
  '780f016b-fed2-4b29-8160-9458d2ac0da0',
  '0adc34aa-1f30-4167-84f7-a8b0b9b86fa6',
  'a1e893e7-173f-4ddb-8c91-4943e7c688e6',
  'dfda3451-fa97-408e-a9ff-2567eba90d3d',
  'bb2669b7-42a1-4381-8935-8f5b900e4873',
  'cb0045f7-d0f0-4d70-b307-73d5a187fc44',
  'bcbe58ec-14f0-44f7-8509-fd6c82c81cd7',
  '1ad3ae4a-d4f4-4a91-9262-553bd21ff29f',
  '06e4c40a-ff6f-4ea4-9992-7645c4db444a',
  'f0d551ad-cb36-4e94-bd55-0f9d6b825231',
  '8324c046-4665-4fc9-a97d-8a619ec99aae',
  '8b415dbf-e7ce-41b8-b8e3-96a9345ce7fb',
  'cf416503-0c6d-40fa-ace8-6d9bc28c578e',
  '88b09465-1168-4666-b44b-d182cd07ccd5',
  '6f392d4b-3de9-4856-b908-ed6c828a64ce',
  'ed3ab6fc-3357-44a5-b6b0-1fee0b5a741e',
  'c7f14aaa-a171-42cb-b725-d1f17687955b',
  'f4bc0795-f49e-4d9a-b90a-ef03f66d934b',
  '87bb6fd8-3e1d-4786-92a9-b5d5135aed1d',
  '0ddb6d90-3eb1-4415-aab5-fcf71818575b',
  'c2223325-1020-4506-ba9c-91b3ed704317',
  '89a326a4-f516-4c1d-8214-77167d32cc3f',
  '46b9f3c2-cc0c-49af-a02e-d1848bc2639a',
  'af04dd9c-7619-4b51-8b83-493c1ca9e311',
  'd263e929-cd49-47bc-a6fc-d4d62411daa1',
  '28a016a3-60f3-44a6-9044-8e7016e5bf6f',
  '893c4265-b8ba-42e5-b1b1-cdc660f21046',
  '6ae1c2ce-90df-45a4-8255-c84501d8ec33',
  '3e61c1c2-04bf-4bfc-b905-5a206fac2d67',
  '59306f3d-6c4a-4e67-81c7-81b06bbe9044',
  'c9995bf6-db58-4f5c-bdc2-ffefa84a9a19',
  'd30d81a8-5665-4090-84da-04ac4e59493b',
  '3a63e51c-c1e5-4465-877c-9f2ab0f8cc55',
  '72f629f4-3283-4143-ad22-e259e9d4445b',
  '8a69be30-43f4-489e-9314-61836253bb77',
  '7bcdcbcd-6067-4ccf-804a-bfa014ed4006',
  '37184f68-7a4b-4fbe-954c-fef28c03874f',
  'a9a5c9d6-eec6-456c-bf44-576ec783c0b0',
  'a37002ef-58bd-48f9-9079-13704bb1d9eb',
  'b59c4c54-3129-49ef-97e9-47b1e2c25f26',
  'a25f37b0-47eb-4032-9d9a-8bb9d2e88a93',
  'a79ad13f-e0de-45c9-82af-97a9fa1feb92',
  '5903d5d2-f78b-4494-98f1-fbcf8f8c27c7',
  '37d8483e-d4e0-43ed-8c3a-2ab7f3b19995',
  '6fde6d57-fd79-4e9e-805c-7d6cc340ca49',
  'dffe21ed-90eb-48fe-b0ec-40deff03eb79',
  'a32465b1-3d13-4e4b-90a9-c195c163a4dd',
  'a4b45197-40c8-4b22-b4ad-274b0bdbaf0b',
  '6912fe3a-fb7e-45e9-912c-b885be8c7e08',
  'a29af2bd-9f12-47f9-a4f3-cb47be5e9692',
  '648bcb00-52d2-4f38-9596-aa42a16ace0b',
  '8053e865-179b-44b6-9ee4-661ecfbf022f'
);
-- Anything added since then whose title or description plainly says so.
update public.job_postings set masters_only = true
where created_at > '2026-12-16 18:12:00+00' and kind <> 'employer'
  and (title ~* '\y(MBA|masters|PhD)\y' or descr ~* '^for (quantitative )?(MBA|master|PhD|graduate students)')
  and title !~* '\y(BS\y|BA\y|bachelor|undergrad)' and split_part(descr, ':', 1) !~* '(bachelor|undergrad)';

notify pgrst, 'reload schema';
select count(*) as marked from public.job_postings where masters_only;
