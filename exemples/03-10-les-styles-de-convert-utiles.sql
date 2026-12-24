-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
declare @d datetime = '20250610 14:05:09';
select convert(char(10), @d, 103) as Francais,
       convert(char(8),  @d, 112) as Compact,
       convert(char(19), @d, 126) as Iso,
       convert(char(8),  @d, 108) as Heure,
       right('00000' + cast(42 as varchar(5)), 5) as SurCinq;
GO
