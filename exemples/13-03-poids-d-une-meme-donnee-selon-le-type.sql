-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
declare @d datetime2(7) = '2025-06-10 14:05:09.1234567';
select datalength(cast('FR-1234' as varchar(10)))  as VarcharOctets,
       datalength(cast('FR-1234' as nvarchar(10))) as NvarcharOctets,
       datalength(cast('FR-1234' as char(50)))     as Char50Octets,
       datalength(cast(@d as datetime))            as DatetimeOctets,
       datalength(cast(@d as date))                as DateOctets;
GO
