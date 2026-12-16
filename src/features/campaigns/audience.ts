import { useQuery } from '@tanstack/react-query';
import { rpc } from '@/lib/rpc';

/** The audience filter, in the shape resolve_audience expects. Every field is optional. */
export interface Audience {
  zone_ids?: string[];
  customer_type?: string;
  sources?: string[];
  districts?: string[];
  tags?: string[];
  service_ids?: string[];
  has_contract?: boolean;
  with_balance?: boolean;
  only_overdue?: boolean;
  registered_from?: string;
  registered_to?: string;
  customer_ids?: string[];
}

export interface AudiencePreview {
  matched: number;
  sms_reachable: number;
  email_reachable: number;
  no_phone: number;
  no_email: number;
  opted_out_of_sms: number;
  no_marketing_consent: number;
  total_owed: number;
  sample: { customer_id: string; name: string | null; phone: string | null; email: string | null;
    sms_opt_in: boolean; marketing_consent: boolean }[];
}

/** Read the preview for a filter. Shared so a page can show the numbers without rebuilding them. */
export function useAudiencePreview(audience: Audience, marketing: boolean) {
  return useQuery({
    queryKey: ['audience-preview', JSON.stringify(audience), marketing],
    queryFn: () => rpc<AudiencePreview>('preview_audience', {
      p_filter: audience, p_marketing: marketing,
    }),
  });
}
